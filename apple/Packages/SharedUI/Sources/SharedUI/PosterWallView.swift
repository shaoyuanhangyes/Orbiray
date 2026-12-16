import NetworkClient
import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 安全渲染本机海报文件（仅读取本地已绑定源内解析出的文件 URL，不发外部请求）。
public struct LocalPosterImage: View {
    public let fileURL: URL?

    public init(fileURL: URL?) {
        self.fileURL = fileURL
    }

    public var body: some View {
        Group {
            if let fileURL, let rendered = loadImage(from: fileURL) {
                rendered
                    .resizable()
                    .scaledToFill()
            } else {
                LinearGradient(
                    colors: [.accentColor.opacity(0.28), .secondary.opacity(0.18)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .overlay {
                    Image(systemName: "play.rectangle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func loadImage(from url: URL) -> Image? {
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        #if os(macOS)
        guard let nsImage = NSImage(contentsOf: url) else { return nil }
        return Image(nsImage: nsImage)
        #else
        guard let uiImage = UIImage(contentsOfFile: url.path) else { return nil }
        return Image(uiImage: uiImage)
        #endif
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
            sub = card.mediaType == "tv_show" ? "剧集" : "电影"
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

public struct PosterWallView: View {
    public let continueWatching: [LibraryItemViewModel]
    public let recentlyAdded: [LibraryItemViewModel]
    public let movies: [LibraryItemViewModel]
    public let tvShows: [LibraryItemViewModel]
    public let isSignedIn: Bool
    public let isLoading: Bool
    public let statusBanner: String?
    public let errorMessage: String?
    public let onSelectItem: (LibraryItemViewModel) -> Void
    public let onOpenLocalFile: () -> Void
    public let onAddFolderSource: (() -> Void)?
    public let onRefresh: (() -> Void)?
    public let onGoToSettings: (() -> Void)?

    let gallery: [GalleryTitle]
    let onSelectGallery: (GalleryTitle) -> Void
    let onBrowseSources: () -> Void
    @State private var expanded: Set<String> = []
    @State private var genre: String?

    public init(
        continueWatching: [LibraryItemViewModel],
        recentlyAdded: [LibraryItemViewModel],
        movies: [LibraryItemViewModel] = [],
        tvShows: [LibraryItemViewModel] = [],
        isSignedIn: Bool = false,
        isLoading: Bool = false,
        statusBanner: String? = nil,
        errorMessage: String? = nil,
        gallery: [GalleryTitle] = [],
        onSelectGallery: @escaping (GalleryTitle) -> Void = { _ in },
        onBrowseSources: @escaping () -> Void = {},
        onSelectItem: @escaping (LibraryItemViewModel) -> Void,
        onOpenLocalFile: @escaping () -> Void,
        onAddFolderSource: (() -> Void)? = nil,
        onRefresh: (() -> Void)? = nil,
        onGoToSettings: (() -> Void)? = nil
    ) {
        self.gallery = gallery
        self.onSelectGallery = onSelectGallery
        self.onBrowseSources = onBrowseSources
        self.continueWatching = continueWatching
        self.recentlyAdded = recentlyAdded
        self.movies = movies
        self.tvShows = tvShows
        self.isSignedIn = isSignedIn
        self.isLoading = isLoading
        self.statusBanner = statusBanner
        self.errorMessage = errorMessage
        self.onSelectItem = onSelectItem
        self.onOpenLocalFile = onOpenLocalFile
        self.onAddFolderSource = onAddFolderSource
        self.onRefresh = onRefresh
        self.onGoToSettings = onGoToSettings
    }

    private struct Card: Identifiable {
        let id: String
        let title: String
        let caption: String
        let poster: URL?
        let wide: URL?
        let progress: Double?
        let series: Bool
        let genres: [String]
        let select: () -> Void
    }

    private func card(_ item: LibraryItemViewModel) -> Card {
        Card(id: item.id, title: item.title, caption: item.subtitle.isEmpty ? item.releaseYear.map(String.init) ?? "" : item.subtitle,
             poster: item.posterFileURL, wide: nil, progress: item.progressFraction,
             series: item.mediaType != "movie", genres: [], select: { onSelectItem(item) })
    }

    private func card(_ item: GalleryTitle) -> Card {
        Card(id: item.id, title: item.title, caption: item.isSeries ? "\(item.seasons.count) 季" : item.year ?? "",
             poster: item.poster, wide: item.backdrop, progress: nil, series: item.isSeries,
             genres: item.genres, select: { onSelectGallery(item) })
    }

    public var body: some View {
        let recent = recentlyAdded.map(card) + gallery.map(card)
        let all = unique(recent + (movies + tvShows + continueWatching).map(card))
        let picks = daily(all)
        let watching = unique(continueWatching.map(card))
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                if let errorMessage { Text(errorMessage).foregroundStyle(.orange) }
                if all.isEmpty {
                    if isLoading { ProgressView() }
                    else {
                        VStack(spacing: 16) {
                            Image(systemName: "film.stack").font(.largeTitle)
                            Text("添加媒体源，开始浏览海报").font(.headline)
                            Button("浏览媒体源", action: onBrowseSources).buttonStyle(.borderedProminent)
                            #if os(macOS)
                            Button("打开本地文件", action: onOpenLocalFile)
                            #endif
                            if !isSignedIn, let onGoToSettings { Button("登录媒体库", action: onGoToSettings) }
                        }.frame(maxWidth: .infinity).padding(.top, 100)
                    }
                } else {
                    let featured = picks.filter { $0.wide != nil }
                    if !watching.isEmpty { shelf("继续观看", watching, wide: true) }
                    else if !featured.isEmpty { shelf("今日推荐", Array(featured.suffix(10)), wide: true) }
                    if all.count > 5 { shelf("每日精选", Array(picks.prefix(20))) }
                    categories(all)
                    shelf("电影", all.filter { !$0.series })
                    shelf("电视剧", all.filter { $0.series })
                }
            }.padding(22)
        }
        .background(Color(white: 0.095).ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .toolbar {
            if let onRefresh { Button(action: onRefresh) { Label("刷新", systemImage: "arrow.clockwise") } }
            #if os(macOS)
            Menu {
                Button("浏览媒体源", action: onBrowseSources)
                Button("打开本地文件", action: onOpenLocalFile)
                if let onAddFolderSource { Button("添加文件夹", action: onAddFolderSource) }
            } label: { Label("添加", systemImage: "plus") }
            #endif
        }
    }

    private func unique(_ cards: [Card]) -> [Card] {
        var seen = Set<String>()
        return cards.filter { seen.insert($0.id).inserted }
    }

    private func daily(_ cards: [Card]) -> [Card] {
        let day = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        func rank(_ card: Card) -> UInt64 {
            card.id.utf8.reduce(UInt64(day)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        }
        return cards.sorted { rank($0) < rank($1) }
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
                Button(expanded.contains(title) ? "收起" : "查看全部") {
                    if expanded.contains(title) { expanded.remove(title) } else { expanded.insert(title) }
                }.buttonStyle(.plain).foregroundStyle(.orange)
            }
        }
    }

    private func tile(_ card: Card, wide: Bool) -> some View {
        let button = ShelfButton(action: card.select) {
            VStack(alignment: .leading, spacing: 5) {
                Color.gray.opacity(0.16).aspectRatio(wide ? 16/9 : 2/3, contentMode: .fit)
                    .overlay { LocalPosterImage(fileURL: wide ? card.wide ?? card.poster : card.poster) }
                    .overlay(alignment: .bottomLeading) {
                        if let progress = card.progress, progress > 0 {
                            GeometryReader { g in
                                Color.orange.frame(width: g.size.width * min(progress, 1))
                            }.frame(height: 4).background(.black.opacity(0.5))
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                Text(card.title).font(.headline).lineLimit(1)
                Text(card.caption).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }.contentShape(Rectangle())
        }
        #if os(tvOS)
        return button.buttonStyle(.card)
        #else
        return button.buttonStyle(.plain)
        #endif
    }

    @ViewBuilder private func categories(_ cards: [Card]) -> some View {
        let names = Array(Set(cards.flatMap(\.genres))).sorted()
        let colors: [Color] = [.purple, .orange, .teal, .indigo, .pink, .blue]
        if !names.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                PagedShelf(ids: names, cardWidth: 220, label: "影视类型") {
                    Text("影视类型").font(.title3.bold())
                } content: {
                    ForEach(Array(names.enumerated()), id: \.element) { index, name in
                        let sample = cards.first { $0.genres.contains(name) }
                        ShelfButton(action: { genre = genre == name ? nil : name }) {
                            Color.black.frame(width: 220, height: 112)
                                .overlay { LocalPosterImage(fileURL: sample?.wide ?? sample?.poster) }
                                .overlay(colors[index % colors.count].opacity(0.58))
                                .overlay { Text(name).font(.title2.bold()).shadow(radius: 4) }
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .overlay { RoundedRectangle(cornerRadius: 10).stroke(genre == name ? Color.orange : .clear, lineWidth: 3) }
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
                                ? "继续播放（\(formatSeconds(activeItem.resumePositionSec))）"
                                : "立即播放",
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
                            Label("在本机重新指定目录…", systemImage: "folder.badge.gearshape")
                        }
                        .buttonStyle(.bordered)
                    }

                    if isLoadingDetail {
                        ProgressView()
                            .controlSize(.small)
                    }
                }

                if !activeItem.isSourceBoundLocally {
                    Text("此媒体源尚未绑定本机文件夹（或目录已移动），出于安全策略不会直接信任服务端路径。请先点击「在本机重新指定目录…」。")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }

                if !activeItem.overview.isEmpty {
                    Text(activeItem.overview)
                        .font(.body)
                        .foregroundStyle(.secondary)
                }

                if !activeItem.episodes.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(activeItem.mediaType == "tv_show" ? "分集（按季集排序）" : "版本 / 文件")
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
