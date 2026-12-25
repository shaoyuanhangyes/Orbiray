import CorePlayer
import ImageIO
import NetworkClient
import SwiftUI

#if os(macOS)
import AppKit
private typealias PosterPlatformImage = NSImage
#else
import UIKit
private typealias PosterPlatformImage = UIImage
#endif

private struct SendablePosterPlatformImage: @unchecked Sendable {
    let image: PosterPlatformImage
}

/// 线程安全本地海报缩略图内存缓存（NSCache），彻底消除主屏幕、文件海报墙与滚动时的主线程同步磁盘解码卡顿。
public final class LocalPosterImageCache: @unchecked Sendable {
    public static let shared = LocalPosterImageCache()
    private let cache: NSCache<NSString, PosterPlatformImage> = {
        let c = NSCache<NSString, PosterPlatformImage>()
        c.countLimit = 400
        c.totalCostLimit = 96 * 1024 * 1024
        return c
    }()

    fileprivate func image(forKey key: String) -> PosterPlatformImage? {
        cache.object(forKey: key as NSString)
    }

    fileprivate func setImage(_ image: PosterPlatformImage, forKey key: String) {
        cache.setObject(image, forKey: key as NSString)
    }

    func cachedSwiftUIImage(forKey key: String) -> Image? {
        image(forKey: key).map(Self.swiftUIImage)
    }

    static func dataCacheKey(prefix: String, data: Data, maxPixelSize: Int) -> String {
        var h: UInt64 = 14695981039346656037
        let n = data.count
        h = (h ^ UInt64(n)) &* 1099511628211
        let headCount = min(16, n)
        for i in 0..<headCount {
            h = (h ^ UInt64(data[i])) &* 1099511628211
        }
        if n > 16 {
            let tailStart = max(headCount, n - 16)
            for i in tailStart..<n {
                h = (h ^ UInt64(data[i])) &* 1099511628211
            }
        }
        return "\(prefix)#\(n)#\(h)#\(maxPixelSize)"
    }

    public func invalidateAll() {
        cache.removeAllObjects()
    }

    fileprivate static func swiftUIImage(_ image: PosterPlatformImage) -> Image {
        #if os(macOS)
        return Image(nsImage: image)
        #else
        return Image(uiImage: image)
        #endif
    }

    fileprivate static func decodeThumbnail(at url: URL, maxPixelSize: Int) -> PosterPlatformImage? {
        guard url.isFileURL else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        if let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) {
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(120, maxPixelSize)
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
                #if os(macOS)
                return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                #else
                return UIImage(cgImage: cgImage)
                #endif
            }
        }
        #if os(macOS)
        return NSImage(contentsOf: url)
        #else
        return UIImage(contentsOfFile: url.path)
        #endif
    }

    fileprivate static func decodeThumbnail(data: Data, maxPixelSize: Int) -> PosterPlatformImage? {
        guard !data.isEmpty else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        if let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) {
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(120, maxPixelSize)
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
                #if os(macOS)
                return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                #else
                return UIImage(cgImage: cgImage)
                #endif
            }
        }
        #if os(macOS)
        return NSImage(data: data)
        #else
        return UIImage(data: data)
        #endif
    }
}

/// 异步降采样解码内存 `Data` 海报图片（供「文件」海报网格复用，彻底避免主线程同步 `UIImage(data:)` / `NSImage(data:)` 掉帧）。
struct AsyncDataPosterImage: View {
    let data: Data?
    let cacheKey: String
    let maxPixelSize: Int
    let placeholderSymbol: String

    @State private var decodedImage: Image?
    @State private var decodedKey: String = ""

    var body: some View {
        let immediate: Image? = {
            guard !cacheKey.isEmpty else { return nil }
            if let hit = LocalPosterImageCache.shared.cachedSwiftUIImage(forKey: cacheKey) {
                return hit
            }
            return decodedKey == cacheKey ? decodedImage : nil
        }()
        Color(white: 0.135)
            .aspectRatio(2/3, contentMode: .fit)
            .overlay {
                if let rendered = immediate {
                    rendered.resizable().scaledToFill()
                } else {
                    Image(systemName: placeholderSymbol)
                        .font(.system(size: 40, weight: .medium))
                        .foregroundStyle(Color.orbirayAccent)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.16)))
            .task(id: cacheKey) {
                guard !cacheKey.isEmpty, let data, !data.isEmpty else {
                    decodedImage = nil
                    decodedKey = ""
                    return
                }
                if let hit = LocalPosterImageCache.shared.cachedSwiftUIImage(forKey: cacheKey) {
                    decodedImage = hit
                    decodedKey = cacheKey
                    return
                }
                let px = maxPixelSize
                let key = cacheKey
                let result = await Task.detached(priority: .userInitiated) {
                    LocalPosterImageCache.decodeThumbnail(data: data, maxPixelSize: px)
                        .map(SendablePosterPlatformImage.init)
                }.value
                guard !Task.isCancelled else { return }
                if let result {
                    LocalPosterImageCache.shared.setImage(result.image, forKey: key)
                    decodedImage = LocalPosterImageCache.swiftUIImage(result.image)
                    decodedKey = key
                } else {
                    decodedImage = nil
                    decodedKey = key
                }
            }
    }
}

/// 安全渲染本机海报文件（优先命中内存缩略图缓存首帧即显，未命中时后台降采样异步解码，绝不阻塞主线程）。
public struct LocalPosterImage: View {
    public let fileURL: URL?
    public let maxPixelSize: Int
    @State private var loadedImage: Image?
    @State private var loadedKey: String = ""

    public init(fileURL: URL?, maxPixelSize: Int = 420) {
        self.fileURL = fileURL
        self.maxPixelSize = maxPixelSize
    }

    private var cacheKey: String {
        guard let fileURL, fileURL.isFileURL else { return "" }
        return "\(fileURL.path)#\(maxPixelSize)"
    }

    public var body: some View {
        let key = cacheKey
        let immediate: Image? = {
            guard !key.isEmpty else { return nil }
            if let hit = LocalPosterImageCache.shared.image(forKey: key) {
                return LocalPosterImageCache.swiftUIImage(hit)
            }
            return loadedKey == key ? loadedImage : nil
        }()
        Group {
            if let rendered = immediate {
                rendered
                    .resizable()
                    .scaledToFill()
            } else {
                LinearGradient(
                    colors: [.accentColor.opacity(0.20), .secondary.opacity(0.14)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .overlay {
                    Image(systemName: "play.rectangle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary.opacity(0.6))
                }
            }
        }
        .task(id: key) {
            guard !key.isEmpty, let url = fileURL else {
                loadedImage = nil
                loadedKey = ""
                return
            }
            if let hit = LocalPosterImageCache.shared.image(forKey: key) {
                loadedImage = LocalPosterImageCache.swiftUIImage(hit)
                loadedKey = key
                return
            }
            let maxPx = maxPixelSize
            let decoded = await Task.detached(priority: .userInitiated) {
                LocalPosterImageCache.decodeThumbnail(at: url, maxPixelSize: maxPx)
                    .map(SendablePosterPlatformImage.init)
            }.value
            guard !Task.isCancelled else { return }
            if let decoded {
                LocalPosterImageCache.shared.setImage(decoded.image, forKey: key)
                loadedImage = LocalPosterImageCache.swiftUIImage(decoded.image)
                loadedKey = key
            } else {
                loadedImage = nil
                loadedKey = key
            }
        }
    }
}

public struct LibraryItemViewModel: Identifiable, Hashable, Sendable {
    public let id: String
    public let sourceId: String?
    public let fileId: String
    public let relativePath: String?
    public let mediaType: String
    public let title: String
    public let subtitle: String
    public let overview: String
    public let releaseYear: Int?
    public let resolution: String?
    public let hdrType: String?
    public let videoCodec: String?
    public let audioCodec: String?
    public let seasonNumber: Int?
    public let episodeNumber: Int?
    public let episodeTitle: String?
    public let resumePositionSec: Double
    public let durationSec: Double
    public let baseRevision: Int64
    public let progressFraction: Double?
    public let localURL: URL?
    public let posterFileURL: URL?
    public let isSourceBoundLocally: Bool
    public let episodes: [LibraryItemViewModel]

    public init(
        id: String,
        sourceId: String? = nil,
        fileId: String? = nil,
        relativePath: String? = nil,
        mediaType: String = "movie",
        title: String,
        subtitle: String = "",
        overview: String = "",
        releaseYear: Int? = nil,
        resolution: String? = nil,
        hdrType: String? = nil,
        videoCodec: String? = nil,
        audioCodec: String? = nil,
        seasonNumber: Int? = nil,
        episodeNumber: Int? = nil,
        episodeTitle: String? = nil,
        resumePositionSec: Double = 0,
        durationSec: Double = 0,
        baseRevision: Int64 = 0,
        progressFraction: Double? = nil,
        localURL: URL? = nil,
        posterFileURL: URL? = nil,
        isSourceBoundLocally: Bool = true,
        episodes: [LibraryItemViewModel] = []
    ) {
        self.id = id
        self.sourceId = sourceId
        self.fileId = fileId ?? id
        self.relativePath = relativePath
        self.mediaType = mediaType
        self.title = title
        self.subtitle = subtitle
        self.overview = overview
        self.releaseYear = releaseYear
        self.resolution = resolution
        self.hdrType = hdrType
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.seasonNumber = seasonNumber
        self.episodeNumber = episodeNumber
        self.episodeTitle = episodeTitle
        self.resumePositionSec = resumePositionSec
        self.durationSec = durationSec
        self.baseRevision = baseRevision
        self.progressFraction = progressFraction
        self.localURL = localURL
        self.posterFileURL = posterFileURL
        self.isSourceBoundLocally = isSourceBoundLocally
        self.episodes = episodes
    }

    public static func from(
        card: LibraryCardDTO,
        localURL: URL? = nil,
        posterFileURL: URL? = nil,
        isSourceBoundLocally: Bool = true,
        episodes: [LibraryItemViewModel] = []
    ) -> LibraryItemViewModel {
        let fraction: Double?
        let resumePos: Double
        let dur: Double
        let rev: Int64
        if let p = card.progress {
            resumePos = p.positionSec
            dur = p.durationSec
            rev = p.revision
            fraction = p.durationSec > 0 ? min(max(p.positionSec / p.durationSec, 0), 1) : nil
        } else {
            resumePos = 0
            dur = 0
            rev = 0
            fraction = nil
        }

        let sub: String
        if let s = card.seasonNumber, let e = card.episodeNumber {
            if let epTitle = card.episodeTitle, !epTitle.isEmpty {
                sub = String(format: "S%02dE%02d · %@", s, e, epTitle)
            } else {
                sub = String(format: "S%02dE%02d", s, e)
            }
        } else if let y = card.releaseYear {
            sub = "\(y)"
        } else {
            sub = card.mediaType == "tv_show" ? uiText("剧集") : uiText("电影")
        }

        return LibraryItemViewModel(
            id: card.id,
            sourceId: card.sourceId,
            fileId: card.fileId,
            relativePath: card.relativePath,
            mediaType: card.mediaType,
            title: card.title,
            subtitle: sub,
            overview: card.episodeOverview ?? card.overview ?? "",
            releaseYear: card.releaseYear,
            resolution: card.resolution,
            hdrType: card.hdrType,
            videoCodec: card.videoCodec,
            audioCodec: card.audioCodec,
            seasonNumber: card.seasonNumber,
            episodeNumber: card.episodeNumber,
            episodeTitle: card.episodeTitle,
            resumePositionSec: resumePos,
            durationSec: dur,
            baseRevision: rev,
            progressFraction: fraction,
            localURL: localURL,
            posterFileURL: posterFileURL,
            isSourceBoundLocally: isSourceBoundLocally,
            episodes: episodes
        )
    }
}

private struct ShelfButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        #if os(macOS)
        // A native button can still fire when the dragged poster follows the pointer.
        label()
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
        #else
        Button(action: action, label: label)
        #endif
    }
}

/// 在详情页滑出或导航栈返回时保护主屏幕/列表的垂直滚动位置，避免回到顶部。
struct OptionalVerticalScrollPreserver: ViewModifier {
    let isObscured: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18, macOS 15, tvOS 18, *) {
            content.modifier(MeasuredVerticalScrollPreserver(isObscured: isObscured))
        } else {
            content
        }
    }
}

@available(iOS 18, macOS 15, tvOS 18, *)
private final class VerticalScrollBox {
    var savedY: CGFloat = 0
    var currentY: CGFloat = 0
    var restoring = false
    var isAppeared = true
}

@available(iOS 18, macOS 15, tvOS 18, *)
private struct MeasuredVerticalScrollPreserver: ViewModifier {
    let isObscured: Bool
    @State private var position = ScrollPosition(edge: .top)
    @State private var box = VerticalScrollBox()

    private func restoreIfNeeded() {
        guard box.savedY > 1 else { return }
        let target = box.savedY
        box.restoring = true
        if abs(box.currentY - target) > 2 {
            position.scrollTo(y: target)
        }
        Task { @MainActor in
            if abs(box.currentY - target) > 2 {
                position.scrollTo(y: target)
            }
            box.restoring = false
        }
    }

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onScrollGeometryChange(for: CGFloat.self) { geo in
                max(0, geo.contentOffset.y + geo.contentInsets.top)
            } action: { _, newY in
                // 仅写入非 @State 引用盒子，避免 120Hz 垂直滚动时每帧触发整页 SwiftUI body 重建。
                box.currentY = newY
                if box.isAppeared && !isObscured && !box.restoring {
                    box.savedY = newY
                }
            }
            .onChange(of: isObscured) { wasObscured, nowObscured in
                if wasObscured && !nowObscured {
                    restoreIfNeeded()
                }
            }
            .onDisappear {
                box.isAppeared = false
            }
            .onAppear {
                let returning = !box.isAppeared
                box.isAppeared = true
                if returning || !isObscured {
                    restoreIfNeeded()
                }
            }
    }
}

public struct PosterWallView: View {
    public let isLoading: Bool
    let isBootstrapping: Bool
    let isObscured: Bool
    let watching: [String: Double]
    let watchingSeasons: [String: Int]
    let seasonWatching: [String: Double]
    let unwatchedCounts: [String: Int]
    let seasonUnwatchedCounts: [String: Int]
    let bookmarkedIDs: Set<String>
    let favoritedIDs: Set<String>
    public let errorMessage: String?
    public let authPromptMessage: String?
    public let onAuthorizeMetadataKey: (() -> Void)?
    public let onOpenLocalFile: () -> Void
    public let onRefresh: (() -> Void)?

    let gallery: [GalleryTitle]
    let onSelectGallery: (GallerySelection) -> Void
    let onPlayGallery: ((GallerySelection) -> Void)?
    let onBrowseSources: () -> Void
    @State private var expanded: Set<String> = []
    @State private var genre: String?

    public init(
        isLoading: Bool = false,
        isBootstrapping: Bool = false,
        isObscured: Bool = false,
        watching: [String: Double] = [:],
        watchingSeasons: [String: Int] = [:],
        seasonWatching: [String: Double] = [:],
        unwatchedCounts: [String: Int] = [:],
        seasonUnwatchedCounts: [String: Int] = [:],
        bookmarkedIDs: Set<String> = [],
        favoritedIDs: Set<String> = [],
        errorMessage: String? = nil,
        authPromptMessage: String? = nil,
        onAuthorizeMetadataKey: (() -> Void)? = nil,
        gallery: [GalleryTitle] = [],
        onSelectGallery: @escaping (GallerySelection) -> Void = { _ in },
        onPlayGallery: ((GallerySelection) -> Void)? = nil,
        onBrowseSources: @escaping () -> Void = {},
        onOpenLocalFile: @escaping () -> Void,
        onRefresh: (() -> Void)? = nil
    ) {
        self.gallery = gallery
        self.onSelectGallery = onSelectGallery
        self.onPlayGallery = onPlayGallery
        self.onBrowseSources = onBrowseSources
        self.isLoading = isLoading
        self.isBootstrapping = isBootstrapping
        self.isObscured = isObscured
        self.watching = watching
        self.watchingSeasons = watchingSeasons
        self.seasonWatching = seasonWatching
        self.unwatchedCounts = unwatchedCounts
        self.seasonUnwatchedCounts = seasonUnwatchedCounts
        self.bookmarkedIDs = bookmarkedIDs
        self.favoritedIDs = favoritedIDs
        self.errorMessage = errorMessage
        self.authPromptMessage = authPromptMessage
        self.onAuthorizeMetadataKey = onAuthorizeMetadataKey
        self.onOpenLocalFile = onOpenLocalFile
        self.onRefresh = onRefresh
    }

    private struct Card: Identifiable {
        let id: String
        let title: String
        var originalTitle: String?
        let caption: String
        let poster: URL?
        let wide: URL?
        let progress: Double?
        let unwatchedCount: Int
        let bookmarked: Bool
        let favorited: Bool
        let series: Bool
        let genres: [String]
        let select: () -> Void
        let quickPlay: (() -> Void)?
    }

    private func seasonCard(_ item: GalleryDisplayItem, progressOverride: Double? = nil, useShowQuickPlay: Bool = false) -> Card {
        let unwatched: Int = {
            guard item.isSeries else { return 0 }
            if let exact = seasonUnwatchedCounts[item.id] { return exact }
            if item.title.seasons.count == 1, let total = unwatchedCounts[item.title.id] { return total }
            return 0
        }()
        let progress = progressOverride ?? seasonWatching[item.id] ?? (item.season == nil ? watching[item.title.id] : nil)
        let selection = item.selection
        let playSelection = useShowQuickPlay ? GallerySelection(title: item.title, season: nil) : selection
        return Card(
            id: item.id,
            title: item.title.title,
            originalTitle: item.title.originalTitle,
            caption: item.isSeries ? item.caption : (item.year ?? ""),
            poster: item.poster,
            wide: item.title.backdrop,
            progress: progress,
            unwatchedCount: unwatched,
            bookmarked: bookmarkedIDs.contains(item.title.id),
            favorited: favoritedIDs.contains(item.title.id),
            series: item.isSeries,
            genres: item.title.genres,
            select: { onSelectGallery(selection) },
            quickPlay: onPlayGallery.map { play in { play(playSelection) } }
        )
    }

    public var body: some View {
        let visibleTitles = gallery.filter {
            $0.poster != nil || watching[$0.id] != nil || bookmarkedIDs.contains($0.id) || favoritedIDs.contains($0.id)
        }
        let expandedItems = GalleryDisplayItem.expand(visibleTitles)
        let all = unique(expandedItems.map { seasonCard($0) })
        let hasUnscrapedOnly = !gallery.isEmpty && all.isEmpty
        let picks = daily(all)

        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                if let authPromptMessage, let onAuthorizeMetadataKey {
                    HStack(spacing: 12) {
                        Image(systemName: "key.fill")
                            .foregroundStyle(Color.orbirayAccent)
                        Text(authPromptMessage)
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.9))
                        Spacer()
                        Button(uiText("授权并补齐元数据", "Authorize & Sync"), action: onAuthorizeMetadataKey)
                            .buttonStyle(.borderedProminent)
                            .tint(Color.orbirayAccent)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                if let errorMessage { Text(errorMessage).foregroundStyle(.orange) }
                if all.isEmpty {
                    if isBootstrapping {
                        Color.clear.frame(maxWidth: .infinity, minHeight: 200)
                    } else if isLoading {
                        ProgressView(uiText("正在扫描媒体源…"))
                    } else {
                        VStack(spacing: 16) {
                            Image(systemName: hasUnscrapedOnly ? "photo.on.rectangle.angled" : "film.stack").font(.largeTitle)
                            Text(hasUnscrapedOnly
                                 ? uiText("已扫描到媒体，但暂无已刮削海报")
                                 : uiText("在「文件」中添加来源，开始浏览海报")).font(.headline)
                            Button(uiText("前往文件"), action: onBrowseSources).buttonStyle(.borderedProminent)
                            #if os(macOS)
                            if !hasUnscrapedOnly {
                                Button(uiText("打开本地文件"), action: onOpenLocalFile)
                            }
                            #endif
                        }
                        .frame(maxWidth: .infinity)
                        #if os(iOS)
                        .multilineTextAlignment(.center)
                        .padding(.vertical, 12)
                        #else
                        .padding(.top, 100)
                        #endif
                    }
                } else {
                    // 「继续观看」按部合并并指向当前正在追的季；「今日推荐」每剧仅展示一张横图，避免多季横图重复。
                    let ongoing: [Card] = unique(visibleTitles.compactMap { show in
                        guard let fraction = watching[show.id] else { return nil }
                        let activeSeason = show.isSeries ? (watchingSeasons[show.id] ?? show.seasonNumbers.first) : nil
                        let display = GalleryDisplayItem(title: show, season: activeSeason)
                        return seasonCard(display, progressOverride: fraction, useShowQuickPlay: true)
                    })
                    let featured: [Card] = daily(unique(visibleTitles.compactMap { show in
                        guard show.backdrop != nil else { return nil }
                        let display = GalleryDisplayItem(title: show, season: show.isSeries ? show.seasonNumbers.first : nil)
                        return seasonCard(display)
                    }))
                    let watchlist = all.filter(\.bookmarked)
                    let favorites = all.filter(\.favorited)
                    if !ongoing.isEmpty { shelf(uiText("继续观看"), ongoing, wide: true) }
                    else if !featured.isEmpty { shelf(uiText("今日推荐"), Array(featured.suffix(10)), wide: true) }
                    if !watchlist.isEmpty { shelf(uiText("待看清单", "Watchlist"), watchlist) }
                    if !favorites.isEmpty { shelf(uiText("我的收藏", "Favorites"), favorites) }
                    if all.count > 5 { shelf(uiText("每日精选"), Array(picks.prefix(20))) }
                    categories(all)
                    shelf(uiText("电影"), all.filter { !$0.series })
                    shelf(uiText("电视剧"), all.filter { $0.series })
                }
            }.padding(22)
        }
        .modifier(OptionalVerticalScrollPreserver(isObscured: isObscured))
        #if os(iOS)
        .defaultScrollAnchor(all.isEmpty ? .center : .top)
        .scrollBounceBehavior(.basedOnSize)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .background(Color(white: 0.095).ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .toolbar {
            if let onRefresh { Button(action: onRefresh) { Label(uiText("刷新"), systemImage: "arrow.clockwise") } }
            #if os(macOS)
            Menu {
                Button(uiText("前往文件"), action: onBrowseSources)
                Button(uiText("打开本地文件"), action: onOpenLocalFile)
            } label: { Label(uiText("添加"), systemImage: "plus") }
            #endif
        }
    }

    private func unique(_ cards: [Card]) -> [Card] {
        var seen = Set<String>()
        return cards.filter { seen.insert($0.id).inserted }
    }

    private func daily(_ cards: [Card]) -> [Card] {
        let day = UInt64(Calendar.current.startOfDay(for: Date()).timeIntervalSince1970)
        // 预计算每张卡片的 FNV-1a 排序键，避免在 O(N log N) 比较回调中重复哈希 UTF-8。
        let keyed: [(rank: UInt64, card: Card)] = cards.map { card in
            let rank = card.id.utf8.reduce(day) { ($0 ^ UInt64($1)) &* 1099511628211 }
            return (rank, card)
        }
        return keyed.sorted { $0.rank < $1.rank }.map(\.card)
    }

    @ViewBuilder private func shelf(_ title: String, _ cards: [Card], wide: Bool = false) -> some View {
        if !cards.isEmpty {
            let width: CGFloat = wide ? 284 : 116
            if expanded.contains(title) {
                VStack(alignment: .leading, spacing: 12) {
                    shelfHeader(title, count: cards.count)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 18)], spacing: 20) {
                        ForEach(cards) { tile($0, wide: false) }
                    }
                }
            } else {
                PagedShelf(ids: cards.map(\.id), cardWidth: width, label: title) {
                    shelfHeader(title, count: cards.count)
                } content: {
                    ForEach(cards) { card in
                        tile(card, wide: wide).frame(width: width).id(card.id)
                    }
                }
            }
        }
    }

    private func shelfHeader(_ title: String, count: Int) -> some View {
        HStack {
            Text(title).font(.title3.bold())
            Spacer()
            if count > 1 {
                Button(expanded.contains(title) ? uiText("收起") : uiText("查看全部")) {
                    if expanded.contains(title) { expanded.remove(title) } else { expanded.insert(title) }
                }.buttonStyle(.plain).foregroundStyle(Color.orbirayAccent)
            }
        }
    }

    private func tile(_ card: Card, wide: Bool) -> some View {
        let action: () -> Void = (wide && card.progress != nil) ? (card.quickPlay ?? card.select) : card.select
        let button = ShelfButton(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                Color.gray.opacity(0.16).aspectRatio(wide ? 16/9 : 2/3, contentMode: .fit)
                    .overlay { LocalPosterImage(fileURL: wide ? card.wide ?? card.poster : card.poster, maxPixelSize: wide ? 760 : 420) }
                    .overlay(alignment: .topLeading) {
                        HStack(spacing: 4) {
                            if card.favorited {
                                Image(systemName: "star.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.yellow)
                                    .padding(4)
                                    .background(.black.opacity(0.55), in: Circle())
                            }
                            if card.bookmarked {
                                Image(systemName: "bookmark.fill")
                                    .font(.caption2)
                                    .foregroundStyle(Color.orbirayAccent)
                                    .padding(4)
                                    .background(.black.opacity(0.55), in: Circle())
                            }
                        }
                        .padding(6)
                    }
                    .overlay(alignment: .topTrailing) {
                        if card.series, card.unwatchedCount > 0 {
                            Text("\(card.unwatchedCount)")
                                .font(.caption2.bold().monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orbirayAccent, in: Capsule())
                                .padding(6)
                        }
                    }
                    .overlay(alignment: .bottomLeading) {
                        if let progress = card.progress, progress > 0 {
                            GeometryReader { g in
                                Color.orbirayAccent.frame(width: g.size.width * min(progress, 1))
                            }.frame(height: 4).background(.black.opacity(0.5))
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                MediaTitleLabel(title: card.title)
                Text(card.caption).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }.contentShape(Rectangle())
        }
        #if os(tvOS)
        return button.buttonStyle(.card)
        #else
        return button.buttonStyle(.plain)
            .contextMenu {
                Button(uiText("查看详情", "Details"), action: card.select)
                if let quickPlay = card.quickPlay {
                    Button(uiText("继续播放", "Play"), action: quickPlay)
                }
            }
        #endif
    }

    @ViewBuilder private func categories(_ cards: [Card]) -> some View {
        let firstByGenre: [String: Card] = {
            var map: [String: Card] = [:]
            for card in cards {
                for g in card.genres where map[g] == nil {
                    map[g] = card
                }
            }
            return map
        }()
        let names = firstByGenre.keys.sorted()
        let colors: [Color] = [.purple, .orange, .teal, .indigo, .pink, .blue]
        if !names.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                PagedShelf(ids: names, cardWidth: 220, label: uiText("影视类型")) {
                    Text(uiText("影视类型")).font(.title3.bold())
                } content: {
                    ForEach(Array(names.enumerated()), id: \.element) { index, name in
                        let sample = firstByGenre[name]
                        ShelfButton(action: { genre = genre == name ? nil : name }) {
                            Color.black.frame(width: 220, height: 112)
                                .overlay { LocalPosterImage(fileURL: sample?.wide ?? sample?.poster, maxPixelSize: 560) }
                                .overlay(colors[index % colors.count].opacity(0.58))
                                .overlay { Text(name).font(.title2.bold()).shadow(radius: 4) }
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .overlay { RoundedRectangle(cornerRadius: 10).stroke(genre == name ? Color.orbirayAccent : .clear, lineWidth: 3) }
                        }.buttonStyle(.plain).id(name)
                    }
                }
                if let genre { shelf(genre, cards.filter { $0.genres.contains(genre) }) }
            }
        }
    }
}

public struct MediaDetailView: View {
    public let item: LibraryItemViewModel
    public let refreshTrigger: UInt64
    public let onLoadDetail: ((String) async -> LibraryItemViewModel?)?
    public let onPlay: (LibraryItemViewModel) -> Void
    public let onRebindSource: ((String) -> Void)?

    @State private var loadedDetail: LibraryItemViewModel?
    @State private var isLoadingDetail = false

    public init(
        item: LibraryItemViewModel,
        refreshTrigger: UInt64 = 0,
        onLoadDetail: ((String) async -> LibraryItemViewModel?)? = nil,
        onPlay: @escaping (LibraryItemViewModel) -> Void,
        onRebindSource: ((String) -> Void)? = nil
    ) {
        self.item = item
        self.refreshTrigger = refreshTrigger
        self.onLoadDetail = onLoadDetail
        self.onPlay = onPlay
        self.onRebindSource = onRebindSource
    }

    private var activeItem: LibraryItemViewModel {
        loadedDetail ?? item
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ZStack(alignment: .bottomLeading) {
                    LocalPosterImage(fileURL: activeItem.posterFileURL)
                        .frame(maxWidth: .infinity)
                        .frame(height: 260)
                        .overlay {
                            LinearGradient(
                                colors: [.clear, .black.opacity(0.82)],
                                startPoint: .center,
                                endPoint: .bottom
                            )
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))

                    VStack(alignment: .leading, spacing: 8) {
                        Text(activeItem.title)
                            .font(.largeTitle.weight(.bold))
                            .foregroundStyle(.white)
                        if !activeItem.subtitle.isEmpty {
                            Text(activeItem.subtitle)
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        MediaSpecBadges(
                            resolution: activeItem.resolution,
                            hdrType: activeItem.hdrType,
                            videoCodec: activeItem.videoCodec,
                            audioCodec: activeItem.audioCodec
                        )
                    }
                    .padding(24)
                }

                HStack(spacing: 12) {
                    Button {
                        onPlay(activeItem)
                    } label: {
                        Label(
                            activeItem.resumePositionSec > 1
                                ? uiText("继续播放（\(formatSeconds(activeItem.resumePositionSec))）", "Resume (\(formatSeconds(activeItem.resumePositionSec)))")
                                : uiText("立即播放"),
                            systemImage: "play.fill"
                        )
                        .font(.headline)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!activeItem.isSourceBoundLocally || activeItem.localURL == nil)

                    if !activeItem.isSourceBoundLocally,
                       let sourceId = activeItem.sourceId,
                       let onRebindSource {
                        Button {
                            onRebindSource(sourceId)
                        } label: {
                            Label(uiText("在本机重新指定目录…"), systemImage: "folder.badge.gearshape")
                        }
                        .buttonStyle(.bordered)
                    }

                    if isLoadingDetail {
                        ProgressView()
                            .controlSize(.small)
                    }
                }

                if !activeItem.isSourceBoundLocally {
                    Text(uiText("此媒体源尚未绑定本机文件夹（或目录已移动），出于安全策略不会直接信任服务端路径。请先点击「在本机重新指定目录…」。"))
                        .font(.callout)
                        .foregroundStyle(Color.orbirayAccent)
                }

                if !activeItem.overview.isEmpty {
                    Text(activeItem.overview)
                        .font(.body)
                        .foregroundStyle(.secondary)
                }

                if !activeItem.episodes.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(activeItem.mediaType == "tv_show" ? uiText("分集（按季集排序）") : uiText("版本 / 文件"))
                            .font(.title3.weight(.semibold))
                        ForEach(activeItem.episodes, id: \.fileId) { ep in
                            Button {
                                onPlay(ep)
                            } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(ep.subtitle.isEmpty ? ep.title : ep.subtitle)
                                            .font(.headline)
                                        if let rel = ep.relativePath {
                                            Text(rel)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        if let p = ep.progressFraction, p > 0 {
                                            ProgressView(value: p)
                                                .frame(maxWidth: 220)
                                        }
                                    }
                                    Spacer()
                                    if ep.resumePositionSec > 1 {
                                        Text(formatSeconds(ep.resumePositionSec))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Image(systemName: "play.circle.fill")
                                        .font(.title3)
                                }
                                .padding(12)
                                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(!ep.isSourceBoundLocally || ep.localURL == nil)
                        }
                    }
                }
            }
            .padding(24)
        }
        .task(id: "\(item.id)#\(refreshTrigger)") {
            guard let onLoadDetail else { return }
            isLoadingDetail = true
            if let fresh = await onLoadDetail(item.id) {
                loadedDetail = fresh
            }
            isLoadingDetail = false
        }
    }

    private func formatSeconds(_ secs: Double) -> String {
        let total = max(0, Int(secs.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}
