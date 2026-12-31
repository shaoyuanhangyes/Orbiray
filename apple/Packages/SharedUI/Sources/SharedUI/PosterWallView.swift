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
    public let errorMessage: String?
    public let authPromptMessage: String?
    public let onAuthorizeMetadataKey: (() -> Void)?
    public let onOpenLocalFile: () -> Void
    public let onRefresh: (() -> Void)?

    let gallery: [GalleryTitle]
    let onSelectGallery: (GallerySelection) -> Void
    let onPlayGallery: ((GallerySelection) -> Void)?
    let onToggleWatched: ((GallerySelection, Bool) -> Void)?
    let onClearContinueWatching: ((GalleryTitle) -> Void)?
    let onToggleBookmarked: ((GalleryTitle, Bool) -> Void)?
    let onToggleFavorited: ((GalleryTitle, Bool) -> Void)?
    let onBrowseSources: () -> Void
    @State private var expanded: Set<String> = []
    @State private var genre: String?
    @State private var activeCollectionId: String?
    @State private var showHomeCustomization = false
    @State private var curatingTitle: GalleryTitle?
    @ObservedObject private var homeStore = HomeCustomizationStore.shared
    @AppStorage("home.sort") private var homeSort = 0
    @AppStorage("home.unwatchedOnly") private var unwatchedOnly = false

    public init(
        isLoading: Bool = false,
        isBootstrapping: Bool = false,
        isObscured: Bool = false,
        watching: [String: Double] = [:],
        watchingUpdatedAt: [String: Date] = [:],
        watchingCaptions: [String: String] = [:],
        watchingSeasons: [String: Int] = [:],
        seasonWatching: [String: Double] = [:],
        unwatchedCounts: [String: Int] = [:],
        seasonUnwatchedCounts: [String: Int] = [:],
        watchedTitleIDs: Set<String> = [],
        watchedCardIDs: Set<String> = [],
        bookmarkedIDs: Set<String> = [],
        favoritedIDs: Set<String> = [],
        errorMessage: String? = nil,
        authPromptMessage: String? = nil,
        onAuthorizeMetadataKey: (() -> Void)? = nil,
        gallery: [GalleryTitle] = [],
        onSelectGallery: @escaping (GallerySelection) -> Void = { _ in },
        onPlayGallery: ((GallerySelection) -> Void)? = nil,
        onToggleWatched: ((GallerySelection, Bool) -> Void)? = nil,
        onClearContinueWatching: ((GalleryTitle) -> Void)? = nil,
        onToggleBookmarked: ((GalleryTitle, Bool) -> Void)? = nil,
        onToggleFavorited: ((GalleryTitle, Bool) -> Void)? = nil,
        onBrowseSources: @escaping () -> Void = {},
        onOpenLocalFile: @escaping () -> Void,
        onRefresh: (() -> Void)? = nil
    ) {
        self.gallery = gallery
        self.onSelectGallery = onSelectGallery
        self.onPlayGallery = onPlayGallery
        self.onToggleWatched = onToggleWatched
        self.onClearContinueWatching = onClearContinueWatching
        self.onToggleBookmarked = onToggleBookmarked
        self.onToggleFavorited = onToggleFavorited
        self.onBrowseSources = onBrowseSources
        self.isLoading = isLoading
        self.isBootstrapping = isBootstrapping
        self.isObscured = isObscured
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
        self.errorMessage = errorMessage
        self.authPromptMessage = authPromptMessage
        self.onAuthorizeMetadataKey = onAuthorizeMetadataKey
        self.onOpenLocalFile = onOpenLocalFile
        self.onRefresh = onRefresh
    }

    private struct Card: Identifiable {
        let id: String
        let selection: GallerySelection
        let galleryTitle: GalleryTitle
        let title: String
        var originalTitle: String?
        let caption: String
        let poster: URL?
        let wide: URL?
        let progress: Double?
        let unwatchedCount: Int
        let isWatched: Bool
        let bookmarked: Bool
        let favorited: Bool
        let series: Bool
        let genres: [String]
        let added: Date
        let year: String
        let rating: Double
        let select: () -> Void
        let quickPlay: (() -> Void)?
    }

    private struct CollectionGroup: Identifiable {
        let id: String
        let name: String
        let cards: [Card]
        var isCustom: Bool = false
        var cover: URL? { cards.first?.wide ?? cards.first?.poster }
    }

    private func seasonCard(
        _ item: GalleryDisplayItem,
        progressOverride: Double? = nil,
        captionOverride: String? = nil,
        useShowQuickPlay: Bool = false
    ) -> Card {
        let unwatched: Int = {
            guard item.isSeries else { return 0 }
            if let exact = seasonUnwatchedCounts[item.id] { return exact }
            if item.title.seasons.count == 1, let total = unwatchedCounts[item.title.id] { return total }
            return 0
        }()
        let progress = progressOverride ?? seasonWatching[item.id] ?? (item.season == nil ? watching[item.title.id] : nil)
        let selection = item.selection
        let playSelection = useShowQuickPlay ? GallerySelection(title: item.title, season: nil) : selection
        let defaultCaption = item.isSeries ? item.caption : (item.year ?? "")
        let isWatched: Bool = {
            if item.isSeries {
                if watchedCardIDs.contains(item.id) { return true }
                return unwatched == 0 && watchedTitleIDs.contains(item.title.id)
            }
            return watchedCardIDs.contains(item.id) || watchedTitleIDs.contains(item.title.id)
        }()
        return Card(
            id: item.id,
            selection: selection,
            galleryTitle: item.title,
            title: item.title.title,
            originalTitle: item.title.originalTitle,
            caption: (captionOverride?.isEmpty == false ? captionOverride! : defaultCaption),
            poster: item.poster,
            wide: item.title.backdrop,
            progress: progress,
            unwatchedCount: unwatched,
            isWatched: isWatched,
            bookmarked: bookmarkedIDs.contains(item.title.id),
            favorited: favoritedIDs.contains(item.title.id),
            series: item.isSeries,
            genres: item.title.genres,
            added: item.title.added,
            year: item.year ?? item.title.year ?? "",
            rating: item.title.rating ?? -1,
            select: { onSelectGallery(selection) },
            quickPlay: onPlayGallery.map { play in { play(playSelection) } }
        )
    }

    private func sortedCards(_ cards: [Card]) -> [Card] {
        let filtered = unwatchedOnly ? cards.filter { !$0.isWatched } : cards
        switch homeSort {
        case 1:
            return filtered.sorted {
                let cmp = $0.title.localizedStandardCompare($1.title)
                return cmp != .orderedSame ? cmp == .orderedAscending : $0.id < $1.id
            }
        case 2:
            return filtered.sorted {
                if $0.year != $1.year { return $0.year > $1.year }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        case 3:
            return filtered.sorted {
                if $0.rating != $1.rating { return $0.rating > $1.rating }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        default:
            return filtered.sorted {
                if $0.added != $1.added { return $0.added > $1.added }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        }
    }

    public var body: some View {
        let visibleTitles = gallery.filter {
            $0.poster != nil || watching[$0.id] != nil || bookmarkedIDs.contains($0.id) || favoritedIDs.contains($0.id)
        }
        let unmatchedTitles = gallery.filter {
            $0.poster == nil && watching[$0.id] == nil && !bookmarkedIDs.contains($0.id) && !favoritedIDs.contains($0.id)
        }
        let expandedItems = GalleryDisplayItem.expand(visibleTitles)
        let all = unique(expandedItems.map { seasonCard($0) })
        let orderedAll = sortedCards(all)
        let unmatchedCards = sortedCards(unique(GalleryDisplayItem.expand(unmatchedTitles).map { seasonCard($0) }))
        let picks = daily(orderedAll)

        #if os(tvOS)
        let pagePadding: CGFloat = 56
        let sectionSpacing: CGFloat = 40
        #else
        let pagePadding: CGFloat = 22
        let sectionSpacing: CGFloat = 26
        #endif

        ScrollView {
            VStack(alignment: .leading, spacing: sectionSpacing) {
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
                if all.isEmpty && unmatchedTitles.isEmpty {
                    if isBootstrapping {
                        Color.clear.frame(maxWidth: .infinity, minHeight: 200)
                    } else if isLoading {
                        ProgressView(uiText("正在扫描媒体源…"))
                    } else {
                        VStack(spacing: 16) {
                            Image(systemName: "film.stack").font(.largeTitle)
                            Text(uiText("在「文件」中添加来源，开始浏览海报")).font(.headline)
                            Button(uiText("前往文件"), action: onBrowseSources).buttonStyle(.borderedProminent)
                            #if os(macOS)
                            Button(uiText("打开本地文件"), action: onOpenLocalFile)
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
                } else if unwatchedOnly && orderedAll.isEmpty && unmatchedCards.isEmpty {
                    VStack(spacing: 16) {
                        Image(systemName: "checkmark.circle").font(.largeTitle).foregroundStyle(Color.orbirayAccent)
                        Text(uiText("暂无未观看影片", "No Unwatched Titles")).font(.headline)
                        Button(uiText("显示全部影片", "Show All Titles")) {
                            unwatchedOnly = false
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 100)
                } else {
                    // 「继续观看」按最近观看时间倒序，并显示精确集号与剩余时长。
                    let ongoing: [Card] = unique(
                        visibleTitles
                            .filter { watching[$0.id] != nil }
                            .sorted {
                                let ld = watchingUpdatedAt[$0.id] ?? .distantPast
                                let rd = watchingUpdatedAt[$1.id] ?? .distantPast
                                if ld != rd { return ld > rd }
                                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
                            }
                            .compactMap { show in
                                guard let fraction = watching[show.id] else { return nil }
                                let activeSeason = show.isSeries ? (watchingSeasons[show.id] ?? show.seasonNumbers.first) : nil
                                let display = GalleryDisplayItem(title: show, season: activeSeason)
                                return seasonCard(
                                    display,
                                    progressOverride: fraction,
                                    captionOverride: watchingCaptions[show.id],
                                    useShowQuickPlay: true
                                )
                            }
                    )
                    let featuredRaw: [Card] = unique(visibleTitles.compactMap { show in
                        guard show.backdrop != nil else { return nil }
                        if show.isSeries {
                            let targetSeason: Int?
                            if unwatchedOnly {
                                targetSeason = show.seasonNumbers.first { s in
                                    !seasonCard(GalleryDisplayItem(title: show, season: s)).isWatched
                                }
                            } else {
                                targetSeason = show.seasonNumbers.first
                            }
                            guard let targetSeason else { return nil }
                            return seasonCard(GalleryDisplayItem(title: show, season: targetSeason))
                        }
                        let card = seasonCard(GalleryDisplayItem(title: show, season: nil))
                        if unwatchedOnly && card.isWatched { return nil }
                        return card
                    })
                    let featured = daily(featuredRaw)
                    let recentlyAdded = Array(orderedAll.sorted { $0.added > $1.added }.prefix(24))
                    let watchlist = orderedAll.filter(\.bookmarked)
                    let favorites = orderedAll.filter(\.favorited)
                    let collections = buildCollections(from: orderedAll)
                    let mergedWatching = seasonWatching.merging(watching) { a, _ in a }
                    let continueShowsRecentFallback = ongoing.isEmpty
                        && homeStore.isSectionVisible(.continueWatching)
                        && homeStore.config.continueWatchingScope == .watchingAndRecent
                        && !recentlyAdded.isEmpty
                    ForEach(homeStore.config.orderedSections) { homeSection in
                        if homeStore.isSectionVisible(homeSection) {
                            switch homeSection {
                            case .continueWatching:
                                let cwStyle = homeStore.config.continueWatchingStyle
                                let useWide = cwStyle != .poster
                                let isCompact = cwStyle == .compact
                                if !ongoing.isEmpty {
                                    shelf(uiText("继续观看"), ongoing, wide: useWide, compact: isCompact, shelfKey: "continueWatching")
                                } else if homeStore.config.continueWatchingScope == .watchingAndRecent && !recentlyAdded.isEmpty {
                                    shelf(uiText("最近添加", "Recently Added"), recentlyAdded, wide: useWide, compact: isCompact, shelfKey: "continueWatchingRecent")
                                }
                            case .libraryShortcuts:
                                EmptyView()
                            case .pinnedShortcuts:
                                ForEach(homeStore.config.pinnedShortcuts) { shortcut in
                                    let matchedDisplay = homeStore.matchingItems(
                                        for: shortcut,
                                        in: expandedItems,
                                        watching: mergedWatching,
                                        unwatchedCounts: seasonUnwatchedCounts,
                                        watchedTitleIDs: watchedTitleIDs,
                                        watchedCardIDs: watchedCardIDs
                                    )
                                    let matchedCards = sortedCards(unique(matchedDisplay.map { seasonCard($0) }))
                                    if !matchedCards.isEmpty {
                                        shelf(shortcut.name, matchedCards, shelfKey: "shortcut.\(shortcut.id)")
                                    }
                                }
                            case .customPlaylists:
                                ForEach(homeStore.config.libraryPlaylists) { pl in
                                    let byTitle = Dictionary(grouping: orderedAll, by: { $0.galleryTitle.id })
                                    let plCards = pl.titleIDs.flatMap { byTitle[$0] ?? [] }
                                    if !plCards.isEmpty {
                                        shelf(pl.name, plCards, shelfKey: "playlist.\(pl.id)")
                                    }
                                }
                            case .recentlyAdded:
                                if !continueShowsRecentFallback && !recentlyAdded.isEmpty {
                                    shelf(uiText("最近添加", "Recently Added"), recentlyAdded, shelfKey: "recentlyAdded")
                                }
                            case .watchlist:
                                if !watchlist.isEmpty { shelf(uiText("待看清单", "Watchlist"), watchlist) }
                            case .favorites:
                                if !favorites.isEmpty { shelf(uiText("我的收藏", "Favorites"), favorites) }
                            case .featured:
                                if !featured.isEmpty { shelf(uiText("今日推荐"), Array(featured.suffix(10)), wide: true) }
                                if picks.count > 5 { shelf(uiText("每日精选"), Array(picks.prefix(20))) }
                            case .collections:
                                collectionsShelf(collections)
                            case .genres:
                                categories(orderedAll)
                            case .movies:
                                shelf(uiText("电影"), orderedAll.filter { !$0.series })
                            case .shows:
                                shelf(uiText("电视剧"), orderedAll.filter { $0.series })
                            case .other:
                                if !unmatchedCards.isEmpty {
                                    shelf(uiText("其他 / 未匹配", "Other / Unmatched"), unmatchedCards)
                                }
                            }
                        }
                    }
                }
            }.padding(pagePadding)
        }
        .sheet(isPresented: $showHomeCustomization) {
            HomeCustomizationSheet(store: homeStore, onClose: { showHomeCustomization = false })
        }
        .sheet(item: $curatingTitle) { title in
            CuratedCollectionAndPlaylistPickerSheet(title: title, store: homeStore, onClose: { curatingTitle = nil })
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
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Picker(uiText("排序", "Sort"), selection: $homeSort) {
                        Text(uiText("最近添加", "Recently Added")).tag(0)
                        Text(uiText("片名", "Title")).tag(1)
                        Text(uiText("年份", "Year")).tag(2)
                        Text(uiText("评分", "Rating")).tag(3)
                    }
                    Divider()
                    Toggle(uiText("仅显示未观看", "Unwatched Only"), isOn: $unwatchedOnly)
                    Divider()
                    Button(uiText("自定义主屏幕与合集…", "Customize Home & Collections…"), systemImage: "slider.horizontal.3") {
                        showHomeCustomization = true
                    }
                } label: {
                    Label(uiText("排序与筛选", "Sort & Filter"), systemImage: unwatchedOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
                if let onRefresh { Button(action: onRefresh) { Label(uiText("刷新"), systemImage: "arrow.clockwise") } }
                #if os(macOS)
                Menu {
                    Button(uiText("前往文件"), action: onBrowseSources)
                    Button(uiText("打开本地文件"), action: onOpenLocalFile)
                } label: { Label(uiText("添加"), systemImage: "plus") }
                #endif
            }
        }
    }

    private func buildCollections(from cards: [Card]) -> [CollectionGroup] {
        var result: [CollectionGroup] = []
        // 1. 用户自建合集（支持混编电影与电视剧）
        for custom in homeStore.config.customCollections where !custom.titleIDs.isEmpty {
            let allowed = Set(custom.titleIDs)
            let matched = cards.filter { allowed.contains($0.galleryTitle.id) }
            if !matched.isEmpty {
                result.append(CollectionGroup(id: "custom:\(custom.id)", name: custom.name, cards: matched, isCustom: true))
            }
        }
        // 2. TMDB 自动系列合集（>=2 部电影）
        var grouped: [Int: (name: String, cards: [Card])] = [:]
        for card in cards where !card.series {
            guard let cid = card.galleryTitle.collectionId,
                  let cname = card.galleryTitle.collectionName,
                  !cname.isEmpty else { continue }
            if grouped[cid] == nil {
                grouped[cid] = (cname, [card])
            } else {
                grouped[cid]?.cards.append(card)
            }
        }
        let tmdbGroups = grouped.compactMap { cid, entry -> CollectionGroup? in
            guard entry.cards.count >= 2 else { return nil }
            let sorted = entry.cards.sorted { $0.year < $1.year }
            return CollectionGroup(id: "tmdb:\(cid)", name: entry.name, cards: sorted, isCustom: false)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        result.append(contentsOf: tmdbGroups)
        return result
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

    @ViewBuilder private func shelf(_ title: String, _ cards: [Card], wide: Bool = false, compact: Bool = false, shelfKey: String? = nil) -> some View {
        let key = shelfKey ?? title
        if !cards.isEmpty {
            #if os(tvOS)
            let width: CGFloat = wide ? (compact ? 380 : 460) : 230
            let gridMin: CGFloat = 230
            let gridSpacing: CGFloat = 36
            #else
            let width: CGFloat = wide ? (compact ? 236 : 284) : 116
            let gridMin: CGFloat = 110
            let gridSpacing: CGFloat = 18
            #endif
            if expanded.contains(key) {
                VStack(alignment: .leading, spacing: 12) {
                    shelfHeader(title, key: key, count: cards.count)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: gridMin), spacing: gridSpacing)], spacing: gridSpacing + 4) {
                        ForEach(cards) { tile($0, wide: false) }
                    }
                }
            } else {
                PagedShelf(ids: cards.map(\.id), cardWidth: width, label: title) {
                    shelfHeader(title, key: key, count: cards.count)
                } content: {
                    ForEach(cards) { card in
                        tile(card, wide: wide).frame(width: width).id(card.id)
                    }
                }
            }
        }
    }

    private func shelfHeader(_ title: String, key: String, count: Int) -> some View {
        HStack {
            Text(title).font(.title3.bold())
            Spacer()
            if count > 1 {
                let toggleBtn = Button(expanded.contains(key) ? uiText("收起") : uiText("查看全部")) {
                    if expanded.contains(key) { expanded.remove(key) } else { expanded.insert(key) }
                }
                #if os(tvOS)
                toggleBtn
                #else
                toggleBtn.buttonStyle(.plain).foregroundStyle(Color.orbirayAccent)
                #endif
            }
        }
    }

    @ViewBuilder private func tileContextMenu(for card: Card) -> some View {
        Button(uiText("查看详情", "Details"), systemImage: "info.circle", action: card.select)
        if let quickPlay = card.quickPlay {
            Button(
                card.progress != nil ? uiText("继续播放", "Resume") : uiText("立即播放", "Play"),
                systemImage: "play.fill",
                action: quickPlay
            )
        }
        if let onToggleWatched {
            Button(
                card.isWatched ? uiText("标记为未看", "Mark as Unwatched") : uiText("标记为已看", "Mark as Watched"),
                systemImage: card.isWatched ? "eye.slash" : "checkmark.circle"
            ) {
                onToggleWatched(card.selection, !card.isWatched)
            }
        }
        if card.progress != nil, let onClearContinueWatching {
            Button(
                uiText("从「继续观看」移除", "Remove from Continue Watching"),
                systemImage: "xmark.circle"
            ) {
                onClearContinueWatching(card.galleryTitle)
            }
        }
        if let onToggleBookmarked {
            Button(
                card.bookmarked ? uiText("移出待看清单", "Remove from Watchlist") : uiText("加入待看清单", "Add to Watchlist"),
                systemImage: card.bookmarked ? "bookmark.slash" : "bookmark"
            ) {
                onToggleBookmarked(card.galleryTitle, !card.bookmarked)
            }
        }
        if let onToggleFavorited {
            Button(
                card.favorited ? uiText("取消收藏", "Remove from Favorites") : uiText("加入我的收藏", "Add to Favorites"),
                systemImage: card.favorited ? "star.slash" : "star"
            ) {
                onToggleFavorited(card.galleryTitle, !card.favorited)
            }
        }
        Button(
            uiText("加入合集 / 片单…", "Add to Collection / Playlist…"),
            systemImage: "text.badge.plus"
        ) {
            curatingTitle = card.galleryTitle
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
            .contextMenu { tileContextMenu(for: card) }
        #else
        return button.buttonStyle(.plain)
            .contextMenu { tileContextMenu(for: card) }
        #endif
    }

    @ViewBuilder private func collectionsShelf(_ collections: [CollectionGroup]) -> some View {
        if !collections.isEmpty {
            #if os(tvOS)
            let cardW: CGFloat = 380
            let cardH: CGFloat = 200
            #else
            let cardW: CGFloat = 236
            let cardH: CGFloat = 122
            #endif
            VStack(alignment: .leading, spacing: 12) {
                PagedShelf(ids: collections.map { "col#\($0.id)" }, cardWidth: cardW, label: uiText("系列合集", "Collections")) {
                    Text(uiText("系列合集", "Collections")).font(.title3.bold())
                } content: {
                    ForEach(collections) { col in
                        let selected = activeCollectionId == col.id
                        let colButton = ShelfButton(action: { activeCollectionId = selected ? nil : col.id }) {
                            Color.black.frame(width: cardW, height: cardH)
                                .overlay { LocalPosterImage(fileURL: col.cover, maxPixelSize: 600) }
                                .overlay(LinearGradient(colors: [.black.opacity(0.15), .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
                                .overlay(alignment: .bottomLeading) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(col.name).font(.headline.bold()).lineLimit(1)
                                        Text(uiText("\(col.cards.count) 部影片", "\(col.cards.count) Movies"))
                                            .font(.caption).foregroundStyle(.white.opacity(0.8))
                                    }
                                    .padding(10)
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .overlay { RoundedRectangle(cornerRadius: 12).stroke(selected ? Color.orbirayAccent : .white.opacity(0.14), lineWidth: selected ? 3 : 1) }
                        }
                        #if os(tvOS)
                        colButton.buttonStyle(.card).id("col#\(col.id)")
                        #else
                        colButton.buttonStyle(.plain).id("col#\(col.id)")
                        #endif
                    }
                }
                if let activeId = activeCollectionId, let col = collections.first(where: { $0.id == activeId }) {
                    shelf(col.name, col.cards)
                }
            }
        }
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
        #if os(tvOS)
        let cardW: CGFloat = 380
        let cardH: CGFloat = 200
        #else
        let cardW: CGFloat = 220
        let cardH: CGFloat = 112
        #endif
        if !names.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                PagedShelf(ids: names, cardWidth: cardW, label: uiText("影视类型")) {
                    Text(uiText("影视类型")).font(.title3.bold())
                } content: {
                    ForEach(Array(names.enumerated()), id: \.element) { index, name in
                        let sample = firstByGenre[name]
                        let btn = ShelfButton(action: { genre = genre == name ? nil : name }) {
                            Color.black.frame(width: cardW, height: cardH)
                                .overlay { LocalPosterImage(fileURL: sample?.wide ?? sample?.poster, maxPixelSize: 560) }
                                .overlay(colors[index % colors.count].opacity(0.58))
                                .overlay { Text(name).font(.title2.bold()).shadow(radius: 4) }
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .overlay { RoundedRectangle(cornerRadius: 10).stroke(genre == name ? Color.orbirayAccent : .clear, lineWidth: 3) }
                        }
                        #if os(tvOS)
                        btn.buttonStyle(.card).id(name)
                        #else
                        btn.buttonStyle(.plain).id(name)
                        #endif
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
                            #if !os(tvOS)
                            .buttonStyle(.plain)
                            #endif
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
