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

    private let columns = [
        GridItem(.adaptive(minimum: 165, maximum: 220), spacing: 18)
    ]

    public init(
        continueWatching: [LibraryItemViewModel],
        recentlyAdded: [LibraryItemViewModel],
        movies: [LibraryItemViewModel] = [],
        tvShows: [LibraryItemViewModel] = [],
        isSignedIn: Bool = false,
        isLoading: Bool = false,
        statusBanner: String? = nil,
        errorMessage: String? = nil,
        onSelectItem: @escaping (LibraryItemViewModel) -> Void,
        onOpenLocalFile: @escaping () -> Void,
        onAddFolderSource: (() -> Void)? = nil,
        onRefresh: (() -> Void)? = nil,
        onGoToSettings: (() -> Void)? = nil
    ) {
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

    private var hasAnyLibraryItems: Bool {
        !continueWatching.isEmpty || !recentlyAdded.isEmpty || !movies.isEmpty || !tvShows.isEmpty
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                headerToolbar

                if let errorMessage {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(errorMessage)
                            .font(.callout)
                        Spacer()
                    }
                    .padding(12)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else if let statusBanner {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(statusBanner)
                            .font(.callout)
                        Spacer()
                    }
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if !continueWatching.isEmpty {
                    sectionHeader("继续观看")
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 16) {
                            ForEach(continueWatching) { item in
                                posterCard(item)
                                    .frame(width: 240)
                            }
                        }
                        .padding(.horizontal, 2)
                    }
                }

                if !hasAnyLibraryItems {
                    emptyStateCard
                } else {
                    if !recentlyAdded.isEmpty {
                        sectionHeader("最近添加")
                        LazyVGrid(columns: columns, spacing: 20) {
                            ForEach(recentlyAdded) { item in
                                posterCard(item)
                            }
                        }
                    }

                    if !movies.isEmpty {
                        sectionHeader("电影")
                        LazyVGrid(columns: columns, spacing: 20) {
                            ForEach(movies) { item in
                                posterCard(item)
                            }
                        }
                    }

                    if !tvShows.isEmpty {
                        sectionHeader("剧集")
                        LazyVGrid(columns: columns, spacing: 20) {
                            ForEach(tvShows) { item in
                                posterCard(item)
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
    }

    private var headerToolbar: some View {
        HStack(spacing: 12) {
            Text("海报墙")
                .font(.largeTitle.weight(.bold))
            if isLoading {
                ProgressView()
                    .controlSize(.small)
            }
            Spacer()
            if isSignedIn {
                if let onAddFolderSource {
                    Button {
                        onAddFolderSource()
                    } label: {
                        Label("添加文件夹", systemImage: "folder.badge.plus")
                    }
                }
                if let onRefresh {
                    Button {
                        onRefresh()
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                }
            } else if let onGoToSettings {
                Button {
                    onGoToSettings()
                } label: {
                    Label("登录以启用海报墙与同步", systemImage: "person.crop.circle")
                }
                .buttonStyle(.bordered)
            }
            Button {
                onOpenLocalFile()
            } label: {
                Label("打开本地视频", systemImage: "play.circle")
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private var emptyStateCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "film.stack")
                .font(.system(size: 38))
                .foregroundStyle(.secondary)
            Text(isSignedIn ? "媒体库暂无影片" : "离线模式就绪")
                .font(.headline)
            Text(
                isSignedIn
                    ? "点击「添加文件夹」将本地影片目录绑定为媒体源并自动扫描生成海报墙；离线也可随时打开本地视频秒开。"
                    : "无需登录即可直接打开本地视频秒开播放，或前往「设置」注册/登录并扫描本地文件夹生成海报墙。"
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 460)

            HStack(spacing: 12) {
                if isSignedIn, let onAddFolderSource {
                    Button("添加本地文件夹", action: onAddFolderSource)
                        .buttonStyle(.borderedProminent)
                } else if let onGoToSettings {
                    Button("前往登录 / 注册", action: onGoToSettings)
                        .buttonStyle(.borderedProminent)
                }
                Button("打开本地视频", action: onOpenLocalFile)
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(36)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.title2.weight(.bold))
    }

    @ViewBuilder
    private func posterCard(_ item: LibraryItemViewModel) -> some View {
        let card = Button {
            onSelectItem(item)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .bottomLeading) {
                    LocalPosterImage(fileURL: item.posterFileURL)
                        .frame(maxWidth: .infinity)
                        .aspectRatio(16 / 10, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                    if let progress = item.progressFraction, progress > 0 {
                        ProgressView(value: min(max(progress, 0), 1))
                            .padding(.horizontal, 10)
                            .padding(.bottom, 8)
                    }
                }

                Text(item.title)
                    .font(.headline)
                    .lineLimit(1)

                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if !item.isSourceBoundLocally {
                    Label("需在本机重新映射目录", systemImage: "folder.badge.questionmark")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }

                MediaSpecBadges(
                    resolution: item.resolution,
                    hdrType: item.hdrType,
                    videoCodec: item.videoCodec,
                    audioCodec: item.audioCodec
                )
            }
            .padding(10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }

        #if os(tvOS)
        card.buttonStyle(.card)
        #else
        card.buttonStyle(.plain)
        #endif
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
