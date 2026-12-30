import Darwin
import CorePlayer
import SharedUI
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#endif
#if canImport(CoreSpotlight) && (os(iOS) || os(macOS))
import CoreSpotlight
#endif
import VFSKit
import PlatformHUD

public enum SidebarDestination: String, CaseIterable, Identifiable {
    case home = "主屏幕"
    case files = "文件"
    case search = "搜索"
    case settings = "设置"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .home: return "film.stack"
        case .search: return "magnifyingglass"
        case .files: return "folder"
        case .settings: return "gearshape"
        }
    }
}

@MainActor
private final class OneShotFlag {
    private var pending: Bool
    init(_ initial: Bool) { self.pending = initial }
    var isPending: Bool { pending }
    func markConsumed() { pending = false }
    func consume() -> Bool {
        guard pending else { return false }
        pending = false
        return true
    }
}

private enum LibrarySearchScope: Int, CaseIterable, Identifiable {
    case all = 0
    case movies = 1
    case shows = 2
    case unwatched = 3
    case ultraHD = 4

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .all: return uiText("全部", "All")
        case .movies: return uiText("电影", "Movies")
        case .shows: return uiText("电视剧", "TV Shows")
        case .unwatched: return uiText("未观看", "Unwatched")
        case .ultraHD: return "4K / HDR"
        }
    }
}

@main
public struct OrbirayApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(OrbirayIOSAppDelegate.self) private var iosAppDelegate
    #endif
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var appState = OrbirayAppState()
    @State private var selectedSection: SidebarDestination? = .home
    @ObservedObject private var theme = OrbirayTheme.shared
    @State private var searchText = ""
    @State private var searchSort = 0
    @State private var searchScope: LibrarySearchScope = .all
    @State private var searchSelection: GallerySelection?
    @State private var selectedGallery: GallerySelection?
    @State private var didInitializeHome = false
    @State private var showOpenURLSheet = false
    @State private var showEditablePlaylistSheet = false
    @State private var showCaptureDeviceSheet = false
    @State private var isPlayingEditableQueue = false
    @State private var launchMusicMode = false
    @StateObject private var editableQueue = EditablePlaylistQueue()
    @State private var editableStreamOptions: [String: OrbirayAppState.StandaloneLaunchPayload] = [:]
    @ObservedObject private var recentHistory = PlaybackHistoryStore.shared
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    #if !os(macOS)
    @State private var homePath = NavigationPath()
    @State private var pendingMobileLaunch: MobileLaunch?
    #endif
    #if os(iOS)
    @State private var choosingFolder = false
    @State private var rebindingID: String?
    #endif
    #if !os(macOS)
    private struct MobileLaunch: Identifiable {
        let id = UUID()
        let title: String
        let sourceKey: String?
        let files: [VFSEntry]
        let selected: Int
        let autoPlayNext: Bool
        let prepare: @MainActor (VFSEntry?) async -> PlaybackLaunchRequest?
    }
    @State private var mobileLaunch: MobileLaunch?
    @State private var isMobilePlayerMinimizedToPiP = false

    private func dismissMobileKeyboardAndModals() {
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                if let root = window.rootViewController, root.presentedViewController != nil {
                    root.dismiss(animated: false)
                }
            }
        }
        #endif
    }

    private func presentMobileLaunch(_ launch: MobileLaunch, musicMode: Bool = false) {
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
        isMobilePlayerMinimizedToPiP = false
        launchMusicMode = musicMode
        mobileLaunch = launch
    }

    private func startPlayback(_ file: VFSEntry, files: [VFSEntry], title: String = "",
                               sourceKey: String? = nil,
                               autoPlayNext: Bool = false,
                               prepare: @escaping @MainActor (VFSEntry) async -> PlaybackLaunchRequest?) {
        guard mobileLaunch == nil || isMobilePlayerMinimizedToPiP else { return }
        let list = files.contains(where: { $0.id == file.id }) ? files : [file]
        presentMobileLaunch(
            MobileLaunch(title: title, sourceKey: sourceKey, files: list, selected: list.firstIndex { $0.id == file.id } ?? 0, autoPlayNext: autoPlayNext) {
                await prepare($0 ?? file)
            },
            musicMode: false
        )
    }

    private func startGallery(_ title: GalleryTitle, file: VFSEntry, startFromBeginning: Bool = false) {
        let files = galleryPlaybackQueue(for: title, startingWith: file)
        let fromStart = OneShotFlag(startFromBeginning)
        startPlayback(file, files: files, title: title.title, sourceKey: title.sourceKey, autoPlayNext: title.isSeries || files.count > 1) { chosen in
            let restart = chosen.id == file.id && fromStart.isPending
            let req = await appState.prepareGalleryPlayback(chosen, sourceKey: title.sourceKey, startFromBeginning: restart)
            if req != nil || chosen.id != file.id {
                fromStart.markConsumed()
            }
            return req
        }
    }
    #else
    @State private var activeFullscreenRequest: PlaybackLaunchRequest?
    @State private var singleFileHasPrevious = false
    @State private var singleFileHasNext = false
    #endif

    /// 文件浏览器的播放队列构造器：
    /// 1) 同一剧集（S01E01 / 第01集）按 (季, 集) 排序并折叠同集多版本；
    /// 2) 同一部多段分盘电影（Part 1 / Part 2、CD1 / CD2）按段号顺序连播；
    /// 3) 同前缀破折号编号番剧（如 `Title - 01.mkv`, `Title - 02.mkv`，排除年份与分辨率）按集号连播；
    /// 4) 其余独立电影仅播放选中文件。
    private func filePlaybackQueue(for entry: VFSEntry, in entries: [VFSEntry]) -> (queue: [VFSEntry], allowAutoNext: Bool) {
        let videos = entries.filter(\.isPlayableVideo)
        let sameSeries = videos.filter { $0.id == entry.id || NextEpisodeResolver.isSameSeriesEpisode(entry, $0) }
        if sameSeries.count > 1 {
            var grouped: [String: [VFSEntry]] = [:]
            var order: [(season: Int, episode: Int, key: String)] = []
            for video in sameSeries {
                guard let se = VideoFilenameMetadataParser.extractSeasonEpisode(from: video) else { continue }
                let key = "s\(se.season)e\(se.episode)"
                if grouped[key] == nil {
                    order.append((se.season, se.episode, key))
                }
                grouped[key, default: []].append(video)
            }
            order.sort { lhs, rhs in
                if lhs.season != rhs.season { return lhs.season < rhs.season }
                if lhs.episode != rhs.episode { return lhs.episode < rhs.episode }
                return lhs.key < rhs.key
            }
            let collapsed: [VFSEntry] = order.compactMap { slot in
                guard let variants = grouped[slot.key], !variants.isEmpty else { return nil }
                if variants.contains(where: { $0.id == entry.id || $0.relativePath == entry.relativePath }) {
                    return entry
                }
                return VideoFilenameMetadataParser.sortVersions(variants).first
            }
            return (collapsed.isEmpty ? [entry] : collapsed, collapsed.count > 1)
        }

        // 多段分盘电影（Part 1 / Part 2 / CD1 / CD2）：按去标签后的规范片名+年份匹配，并折叠同段多版本。
        let entryParsed = VideoFilenameMetadataParser.parse(filename: entry.name)
        if entryParsed.partNumber != nil {
            func canonicalPartMovieKey(_ name: String, parsed: VideoFilenameMetadataParser.Parsed) -> String {
                let q = TMDBMetadataCacheService.extractSearchQuery(from: name)
                let titleKey = q.title.isEmpty ? parsed.cleanTitle.lowercased() : q.title.lowercased()
                return "\(titleKey)#\(q.year ?? "")"
            }
            let baseKey = canonicalPartMovieKey(entry.name, parsed: entryParsed)
            var byPart: [Int: [VFSEntry]] = [:]
            for v in videos {
                let p = VideoFilenameMetadataParser.parse(filename: v.name)
                guard let part = p.partNumber,
                      canonicalPartMovieKey(v.name, parsed: p) == baseKey else { continue }
                byPart[part, default: []].append(v)
            }
            if byPart.count > 1 {
                let ordered: [VFSEntry] = byPart.keys.sorted().compactMap { part in
                    guard let variants = byPart[part], !variants.isEmpty else { return nil }
                    if variants.contains(where: { $0.id == entry.id || $0.relativePath == entry.relativePath }) {
                        return entry
                    }
                    return VideoFilenameMetadataParser.sortVersions(variants).first
                }
                if ordered.count > 1 {
                    return (ordered, true)
                }
            }
        }

        // 同前缀破折号编号番剧（如 `Show Name - 01.mkv`, `Show Name - 02 [1080p].mkv`）
        if let basePair = Self.dashEpisodePrefixAndNumber(for: entry.name) {
            let matched = videos.compactMap { v -> (entry: VFSEntry, num: Int)? in
                guard let pair = Self.dashEpisodePrefixAndNumber(for: v.name),
                      pair.prefix == basePair.prefix else { return nil }
                return (v, pair.number)
            }
            var byNum: [Int: [VFSEntry]] = [:]
            for item in matched { byNum[item.num, default: []].append(item.entry) }
            if byNum.count > 1 {
                let ordered: [VFSEntry] = byNum.keys.sorted().compactMap { num in
                    guard let variants = byNum[num], !variants.isEmpty else { return nil }
                    if variants.contains(where: { $0.id == entry.id || $0.relativePath == entry.relativePath }) {
                        return entry
                    }
                    return VideoFilenameMetadataParser.sortVersions(variants).first
                }
                if ordered.count > 1 {
                    return (ordered, true)
                }
            }
        }

        return ([entry], false)
    }

    private static let dashEpisodeRegex = try? NSRegularExpression(
        pattern: #"^(.+?)\s+-\s+(\d{1,4})(?:v\d+)?(?:\s|$|[\[\(\.\-_])"#
    )
    private static let nonEpisodeNumbers: Set<Int> = [480, 576, 720, 1080, 1440, 2160, 4320]

    private static func dashEpisodePrefixAndNumber(for filename: String) -> (prefix: String, number: Int)? {
        let stem = (filename as NSString).deletingPathExtension
        let ns = stem as NSString
        guard let regex = dashEpisodeRegex,
              let match = regex.firstMatch(in: stem, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 3 else { return nil }
        let prefix = ns.substring(with: match.range(at: 1))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let numStr = ns.substring(with: match.range(at: 2))
        guard !prefix.isEmpty, let num = Int(numStr), num > 0, num <= 2500 else { return nil }
        if (1900...2099).contains(num) || nonEpisodeNumbers.contains(num) { return nil }
        return (prefix, num)
    }

    private func toggleSelectionWatched(_ selection: GallerySelection, watched: Bool) {
        if let season = selection.season {
            appState.setSeasonWatched(watched, title: selection.title, season: season)
        } else {
            appState.setTitleWatched(watched, title: selection.title)
        }
    }

    private func triggerCastSearch(_ actorName: String) {
        searchText = actorName
        searchScope = .all
        searchSelection = nil
        selectedGallery = nil
        #if !os(macOS)
        homePath = NavigationPath()
        #endif
        selectedSection = .search
    }

    private func galleryPlaybackQueue(for title: GalleryTitle, startingWith entry: VFSEntry) -> [VFSEntry] {
        if title.isSeries {
            return title.seasonNumbers.flatMap { title.representativeEpisodes(inSeason: $0, preferring: entry) }
        }
        // 电影多段分盘（Part 1 / Part 2）保留顺序连播；普通多画质/多剪辑版仅播放选定版本。
        let versions = title.versions(for: entry)
        let partNums = versions.compactMap { VideoFilenameMetadataParser.parse(filename: $0.name).partNumber }
        if versions.count > 1 && partNums.count == versions.count && Set(partNums).count == versions.count {
            return versions
        }
        return [entry]
    }

    #if os(macOS)
    @FocusedValue(\.externalOpen) private var externalOpen
    @State private var pending: PendingPlayback?
    @State private var failure: String?
    @State private var playlist: [PendingPlayback] = []
    @State private var index = 0
    @State private var playlistAutoPlayNext = false
    private var showingPlayer: Bool { pending != nil || activeFullscreenRequest != nil || failure != nil }
    private var isStandaloneLocalSingleFile: Bool {
        guard playlist.count == 1, let req = activeFullscreenRequest else { return false }
        return req.url.isFileURL && req.sourceKey == nil && req.itemId == nil
    }
    private var hasActiveMacModalOrSheet: Bool {
        NSApp.modalWindow != nil
            || NSApp.keyWindow?.attachedSheet != nil
            || NSApp.keyWindow?.sheetParent != nil
            || NSApp.mainWindow?.attachedSheet != nil
    }

    private func playList<T: Identifiable>(_ entries: [T], selected: T,
        label: (T) -> String = { _ in "" },
        autoPlayNext: Bool = false,
        fromEditableQueue: Bool = false,
        error: @escaping @MainActor () -> String? = { nil },
        load: @escaping @MainActor (T) async -> PlaybackLaunchRequest?) {
        let position = entries.firstIndex { $0.id == selected.id }
        let list = position == nil ? [selected] : entries
        isPlayingEditableQueue = fromEditableQueue
        if !fromEditableQueue {
            launchMusicMode = false
        }
        playlistAutoPlayNext = autoPlayNext
        playlist = list.map { entry in PendingPlayback(title: label(entry), error: error) { await load(entry) } }
        selectVideo(position ?? 0)
    }

    private func moveVideo(_ delta: Int) {
        let next = index + delta
        if isStandaloneLocalSingleFile, let file = activeFullscreenRequest?.url {
            Task {
                guard let url = await adjacentVideo(file, delta: delta),
                      activeFullscreenRequest?.url == file else { return }
                openFile(url)
            }
        } else {
            selectVideo(next)
        }
    }

    private func selectVideo(_ next: Int) {
        guard playlist.indices.contains(next) else { return }
        index = next
        if isPlayingEditableQueue && editableQueue.items.indices.contains(next) {
            editableQueue.currentIndex = next
        }
        failure = nil
        activeFullscreenRequest = nil
        pending = PendingPlayback(title: playlist[next].title, error: playlist[next].error, load: playlist[next].load)
    }

    private func finishPlayback() {
        pending = nil
        failure = nil
        activeFullscreenRequest = nil
        playlist = []
        playlistAutoPlayNext = false
        isPlayingEditableQueue = false
        launchMusicMode = false
        showEditablePlaylistSheet = false
    }

    private func openFile(_ url: URL) {
        openFile(url, startPosition: 0, title: nil)
    }

    private func openFile(_ url: URL, startPosition: Double, title: String?) {
        if let deepLink = OrbirayDeepLink.parse(url) {
            handleDeepLink(deepLink)
            return
        }
        if url.isFileURL && ["m3u", "m3u8"].contains(url.pathExtension.lowercased()),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            let parsed = M3UPlaylistCodec.parse(text, relativeTo: url.deletingLastPathComponent())
            if !parsed.isEmpty {
                playEditableQueue(parsed, startAt: 0)
                return
            }
        }
        let item = PlaylistQueueItem(url: url, title: title)
        playEditableQueue([item], startAt: 0, initialStartPosition: startPosition)
    }

    private func makeLaunchRequest(for qItem: PlaylistQueueItem, startPosition: Double = 0) -> PlaybackLaunchRequest? {
        guard let targetURL = qItem.url else { return nil }
        if let opts = editableStreamOptions[qItem.id] {
            return appState.makeDirectStreamLaunchRequest(
                url: targetURL,
                title: qItem.title,
                headers: opts.headers,
                hintsExtension: opts.hintsExtension,
                startPosition: startPosition > 0 ? startPosition : opts.startPosition,
                subtitleURLs: opts.subtitleURLs
            )
        }
        return PlaybackLaunchRequest(url: targetURL, title: qItem.title, startPosition: startPosition)
    }

    private func playEditableQueue(
        _ items: [PlaylistQueueItem],
        startAt idx: Int = 0,
        musicMode: Bool = false,
        initialStartPosition: Double = 0
    ) {
        guard !items.isEmpty else { return }
        launchMusicMode = musicMode
        editableQueue.replace(with: items, selecting: idx)
        let selectedItem = editableQueue.items[editableQueue.currentIndex]
        let oneShotStart = OneShotFlag(initialStartPosition > 0)
        playList(
            editableQueue.items,
            selected: selectedItem,
            label: { $0.title },
            autoPlayNext: editableQueue.items.count > 1,
            fromEditableQueue: true
        ) { qItem in
            let startPos = (qItem.id == selectedItem.id && oneShotStart.consume()) ? initialStartPosition : 0
            return makeLaunchRequest(for: qItem, startPosition: startPos)
        }
    }

    private func syncEditableQueueChangesIfActive() {
        guard isPlayingEditableQueue else { return }
        if editableQueue.items.isEmpty {
            finishPlayback()
            return
        }
        let currentItemID = editableQueue.currentItem?.id
        playlistAutoPlayNext = editableQueue.items.count > 1
        playlist = editableQueue.items.map { qItem in
            PendingPlayback(title: qItem.title, error: { nil }) {
                makeLaunchRequest(for: qItem)
            }
        }
        if let currentItemID, let newIdx = editableQueue.items.firstIndex(where: { $0.id == currentItemID }) {
            index = newIdx
        } else {
            index = min(max(0, editableQueue.currentIndex), max(0, playlist.count - 1))
        }
    }

    private func playDirectStream(
        url: URL,
        title: String,
        headers: [String: String]? = nil,
        hintsExtension: String? = nil,
        startPosition: Double = 0,
        musicMode: Bool = false,
        inNewWindow: Bool = false,
        subtitleURLs: [(label: String, url: URL)] = []
    ) {
        let payload = OrbirayAppState.StandaloneLaunchPayload(
            url: url,
            title: title,
            headers: headers,
            hintsExtension: hintsExtension,
            startPosition: startPosition,
            musicMode: musicMode,
            subtitleURLs: subtitleURLs
        )
        if inNewWindow {
            appState.registerPendingStandaloneLaunch(payload)
            openWindow(id: "external-video", value: url)
            return
        }
        launchMusicMode = musicMode
        let qItem = PlaylistQueueItem(url: url, title: title)
        editableStreamOptions[qItem.id] = payload
        editableQueue.replace(with: [qItem], selecting: 0)
        // 在 load 闭包内按次生成 playbackSessionId，确保网络流失败重试或列表编辑后不丢请求头与站点字幕。
        playList([qItem], selected: qItem, label: { $0.title }, fromEditableQueue: true) { item in
            makeLaunchRequest(for: item, startPosition: startPosition)
        }
    }

    private func handleDeepLink(_ link: OrbirayDeepLink) {
        let fallbackTitle = link.targetURL.lastPathComponent
        let cleanFallback = (fallbackTitle.isEmpty || fallbackTitle == "/") ? (link.targetURL.host ?? link.targetURL.absoluteString) : fallbackTitle
        playDirectStream(
            url: link.targetURL,
            title: link.title ?? cleanFallback,
            startPosition: link.startSeconds,
            musicMode: link.musicMode,
            inNewWindow: link.newWindow
        )
    }

    private func advanceForLoopMode(_ mode: PlaybackLoopMode) -> Bool {
        guard playlist.count > 1 else { return false }
        let nextIdx: Int?
        switch mode {
        case .playlist:
            nextIdx = (index + 1) % playlist.count
        case .shuffle:
            nextIdx = playlist.indices.filter { $0 != index }.randomElement()
        default:
            nextIdx = nil
        }
        guard let nextIdx else { return false }
        selectVideo(nextIdx)
        return true
    }

    @StateObject private var playbackSize = PlaybackWindowSizing()
    #endif

    public init() {
        // A disconnected stream must fail its write with EPIPE instead of
        // terminating the whole player, including when native libraries write.
        signal(SIGPIPE, SIG_IGN)
    }

    @AppStorage(MediaLanguage.metadata.key) private var metadataLanguage = "auto"
    @AppStorage(MediaLanguage.artwork.key) private var artworkLanguage = "auto"
    @AppStorage(AppLanguage.key) private var language = "zh-Hans"

    public var body: some Scene {
        #if os(macOS)
        // macOS 库模式主窗口（NavigationSplitView 毛玻璃侧边栏）
        Window("Orbiray", id: "library") {
            NavigationSplitView {
                List(SidebarDestination.allCases, selection: $selectedSection) { section in
                    Label(uiText(section.rawValue), systemImage: section.systemImage)
                        .tag(section)
                }
                .navigationSplitViewColumnWidth(min: 180, ideal: 210)
            } detail: {
                detailContent
            }
            .modifier(LibraryFullScreenToolbar(showingPlayer: showingPlayer))
            .overlay {
                PlaybackHost(active: showingPlayer, sizing: playbackSize, onClose: finishPlayback) {
                    SlidingPlayback(pending: pending, cancel: finishPlayback) {
                        if let failure {
                            PlaybackFailure(message: failure, standalone: false,
                                retry: { selectVideo(index) }, close: finishPlayback)
                        } else if let request = activeFullscreenRequest {
                            let macQueue = PlayerQueue(
                                title: request.title,
                                labels: playlist.enumerated().map { idx, item in
                                    item.title.isEmpty ? uiText("第 \(idx + 1) 项", "Item \(idx + 1)") : item.title
                                },
                                selected: index,
                                autoPlayNext: playlistAutoPlayNext,
                                select: { chosen in selectVideo(chosen) }
                            )
                            playbackView(request)
                                .environmentObject(playbackSize)
                                .environment(\.playerQueue, macQueue)
                                .environment(\.playbackActions, PlaybackActions(
                                    retry: { selectVideo(index) }, open: openFile,
                                    move: moveVideo,
                                    hasPrevious: playlist.indices.contains(index - 1) || (isStandaloneLocalSingleFile && singleFileHasPrevious),
                                    hasNext: playlist.indices.contains(index + 1) || (isStandaloneLocalSingleFile && singleFileHasNext),
                                    autoPlayNext: playlistAutoPlayNext && playlist.indices.contains(index + 1),
                                    nextTitle: playlist.indices.contains(index + 1) ? (playlist[index + 1].title.isEmpty ? uiText("下一集", "Next Episode") : playlist[index + 1].title) : nil,
                                    openPlaylist: isPlayingEditableQueue ? { showEditablePlaylistSheet = true } : nil,
                                    advanceForLoopMode: { advanceForLoopMode($0) }))
                                .id(request.id)
                        }
                    }
                }
                .ignoresSafeArea()
                .allowsHitTesting(showingPlayer)
            }
            .task(id: activeFullscreenRequest?.id) {
                guard isStandaloneLocalSingleFile, let file = activeFullscreenRequest?.url else {
                    singleFileHasPrevious = false
                    singleFileHasNext = false
                    return
                }
                async let prev = adjacentVideo(file, delta: -1)
                async let next = adjacentVideo(file, delta: 1)
                let (p, n) = await (prev, next)
                guard !Task.isCancelled, activeFullscreenRequest?.url == file, isStandaloneLocalSingleFile else { return }
                singleFileHasPrevious = p != nil
                singleFileHasNext = n != nil
            }
            .task(id: pending?.id) {
                guard let operation = pending else { return }
                let request = await operation.load()
                guard !Task.isCancelled, pending?.id == operation.id else {
                    if let id = request?.playbackSessionId {
                        await appState.releasePlaybackSession(id: id)
                    }
                    return
                }
                if request == nil {
                    failure = operation.error()
                        ?? uiText("无法访问视频，请检查文件位置和媒体源连接。")
                }
                activeFullscreenRequest = request
                pending = nil
            }
            .onChange(of: activeFullscreenRequest?.playbackSessionId) { previous, _ in
                // A fast cancellation can remove a prepared request before the player mounts.
                if let previous { Task { await appState.releasePlaybackSession(id: previous) } }
            }
            .onChange(of: appState.pendingSwitchToSourcesSidebar) { _, shouldSwitch in
                if shouldSwitch {
                    selectedSection = .files
                    appState.pendingSwitchToSourcesSidebar = false
                }
            }
            .onChange(of: appState.activeGallerySourceKeys) { _, keys in
                if let item = selectedGallery, !keys.contains(item.title.sourceKey) { selectedGallery = nil }
                if let item = searchSelection, !keys.contains(item.title.sourceKey) { searchSelection = nil }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    appState.flushPendingPersistenceAndSync()
                }
            }
            .environment(\.locale, Locale(identifier: language))
            .preferredColorScheme(.dark)
            .tint(theme.accent)
            .id(language)
            .task(id: [metadataLanguage, artworkLanguage]) {
                guard appState.hasCompletedInitialSourceLoad else { return }
                await appState.refreshMediaLanguages()
            }
            .onChange(of: language) { _, _ in Task { await appState.refreshGallery(); await appState.refreshMetadataCacheSummary() } }
            .onOpenURL { url in
                if handleTitleDeepLinkIfMatched(url) { return }
                if let link = OrbirayDeepLink.parse(url) {
                    handleDeepLink(link)
                } else {
                    openFile(url)
                }
            }
            #if canImport(CoreSpotlight) && (os(iOS) || os(macOS))
            .onContinueUserActivity(CSSearchableItemActionType) { activity in
                if let titleID = OrbiraySpotlightIndexer.titleID(from: activity) {
                    openTitleByID(titleID)
                }
            }
            #endif
            .onReceive(NotificationCenter.default.publisher(for: .orbirayEcosystemResumeWatching)) { _ in
                resumeMostRecentWatching()
            }
            .onReceive(NotificationCenter.default.publisher(for: .orbirayEcosystemOpenSearch)) { note in
                selectedSection = .search
                if let query = note.object as? String {
                    searchText = query
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .orbirayEcosystemRefreshLibrary)) { _ in
                appState.rescanAll()
            }
            .onReceive(NotificationCenter.default.publisher(for: .orbirayEcosystemOpenTitle)) { note in
                if let titleID = note.object as? String {
                    openTitleByID(titleID)
                }
            }
            .sheet(isPresented: $showOpenURLSheet) {
                OpenNetworkStreamSheet(
                    onPlayResolved: { url, title, headers, ext, music, newWin, subs in
                        playDirectStream(
                            url: url,
                            title: title,
                            headers: headers,
                            hintsExtension: ext,
                            musicMode: music,
                            inNewWindow: newWin,
                            subtitleURLs: subs
                        )
                    },
                    onClose: { showOpenURLSheet = false }
                )
            }
            .sheet(isPresented: $showEditablePlaylistSheet, onDismiss: {
                syncEditableQueueChangesIfActive()
            }) {
                EditablePlaylistSheet(
                    queue: editableQueue,
                    onSelectIndex: { chosenIdx in
                        guard editableQueue.items.indices.contains(chosenIdx) else { return }
                        playEditableQueue(editableQueue.items, startAt: chosenIdx, musicMode: launchMusicMode)
                    },
                    onClose: { showEditablePlaylistSheet = false }
                )
            }
            .sheet(isPresented: $showCaptureDeviceSheet) {
                CaptureDeviceLiveSheet(onClose: { showCaptureDeviceSheet = false })
            }
        }
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(after: .newItem) {
                Button(uiText("打开本地视频…")) {
                    guard !hasActiveMacModalOrSheet else { return }
                    openLocalVideoInLightMode()
                }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(showingPlayer && externalOpen == nil)

                Button(uiText("打开网络流 URL…", "Open Network Stream URL…")) {
                    guard !hasActiveMacModalOrSheet else { return }
                    showOpenURLSheet = true
                }
                .keyboardShortcut("u", modifiers: [.command, .shift])

                Button(uiText("新建独立播放窗口", "New Player Window")) {
                    openWindow(id: "external-video")
                }
                .keyboardShortcut("n", modifiers: .command)

                Button(uiText("打开采集设备 / 摄像头…", "Open Capture Device / Camera…")) {
                    guard !hasActiveMacModalOrSheet else { return }
                    showCaptureDeviceSheet = true
                }
                .keyboardShortcut("d", modifiers: [.command, .option])

                Menu(uiText("最近打开", "Open Recent")) {
                    if recentHistory.items.isEmpty {
                        Text(uiText("暂无最近记录", "No Recent Items"))
                    } else {
                        ForEach(recentHistory.items.prefix(15)) { item in
                            Button(item.title) {
                                guard let url = item.url else { return }
                                if url.isFileURL {
                                    openFile(url, startPosition: item.lastPosition, title: item.title)
                                } else {
                                    playDirectStream(url: url, title: item.title, startPosition: item.lastPosition)
                                }
                            }
                        }
                        Divider()
                        Button(uiText("清除最近记录", "Clear Menu")) {
                            recentHistory.clearAll()
                        }
                    }
                }

                Divider()

                Button(uiText("添加本地文件夹来源…")) {
                    guard !hasActiveMacModalOrSheet else { return }
                    selectedSection = .files
                    pickAndAddLocalFolderSource()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(showingPlayer || externalOpen != nil)

                Divider()

                Button(uiText("刷新媒体库", "Refresh Library")) {
                    guard !hasActiveMacModalOrSheet else { return }
                    appState.rescanAll()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(showingPlayer || externalOpen != nil)
            }
            CommandMenu(uiText("导航", "Navigate")) {
                Button(uiText("主屏幕", "Home")) {
                    guard !hasActiveMacModalOrSheet else { return }
                    selectedSection = .home
                }
                .keyboardShortcut("1", modifiers: .command)
                .disabled(showingPlayer || externalOpen != nil)
                Button(uiText("文件", "Files")) {
                    guard !hasActiveMacModalOrSheet else { return }
                    selectedSection = .files
                }
                .keyboardShortcut("2", modifiers: .command)
                .disabled(showingPlayer || externalOpen != nil)
                Button(uiText("搜索", "Search")) {
                    guard !hasActiveMacModalOrSheet else { return }
                    selectedSection = .search
                }
                .keyboardShortcut("3", modifiers: .command)
                .disabled(showingPlayer || externalOpen != nil)
                Button(uiText("设置", "Settings")) {
                    guard !hasActiveMacModalOrSheet else { return }
                    selectedSection = .settings
                }
                .keyboardShortcut("4", modifiers: .command)
                .disabled(showingPlayer || externalOpen != nil)
                Divider()
                Button(uiText("搜索片库…", "Find in Library…")) {
                    guard !hasActiveMacModalOrSheet else { return }
                    selectedSection = .search
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(showingPlayer || externalOpen != nil)
            }
        }

        WindowGroup(uiText("视频播放"), id: "external-video", for: URL.self) { $initialURL in
            ExternalVideo(
                initialURL: initialURL,
                appState: appState,
                preferNative: appState.preferNativeDolbyMode,
                onSearchOnlineSubtitles: { query, season, episode, languages in
                    await appState.searchOnlineSubtitles(query: query, season: season, episode: episode, languages: languages)
                },
                onDownloadOnlineSubtitle: { result, mediaKey in
                    try await appState.downloadOnlineSubtitle(result, mediaKey: mediaKey)
                },
                resolveCachedOnlineSubtitles: { key in
                    appState.cachedOnlineSubtitles(for: key)
                }
            )
        }
        .handlesExternalEvents(matching: ["*"])
        .defaultSize(width: 960, height: 540)
        .windowStyle(.hiddenTitleBar)

        #else
        WindowGroup {
            mobileRootWithEcosystem
        }
        #endif
    }

    #if !os(macOS)
    private var mobileRootStage: some View {
        let isPlayerOverlayActive = mobileLaunch != nil && !isMobilePlayerMinimizedToPiP
        return ZStack {
            TabView(selection: $selectedSection) {
                NavigationStack(path: $homePath) { posterWallView }
                    .tabItem { Label(uiText("主屏幕"), systemImage: "play") }.tag(Optional(SidebarDestination.home))
                NavigationStack { filesView }
                    .tabItem { Label(uiText("文件"), systemImage: "folder") }.tag(Optional(SidebarDestination.files))
                searchView
                    .tabItem { Label(uiText("搜索"), systemImage: "magnifyingglass") }.tag(Optional(SidebarDestination.search))
                NavigationStack { settingsView }
                    .tabItem { Label(uiText("设置"), systemImage: "gearshape") }.tag(Optional(SidebarDestination.settings))
            }
            #if os(iOS)
            .modifier(AdaptiveSidebarTabStyle())
            #elseif os(tvOS)
            .disabled(isPlayerOverlayActive)
            #endif
            .background(Color.black.ignoresSafeArea())
            .accessibilityHidden(isPlayerOverlayActive)
            .id(language)
            .zIndex(1)

            if let launch = mobileLaunch {
                MobilePlayerHost(
                    sessionID: launch.id,
                    title: launch.title,
                    sourceKey: launch.sourceKey,
                    files: launch.files,
                    initial: launch.selected,
                    autoPlayNext: launch.autoPlayNext,
                    initialMusicMode: launchMusicMode,
                    isMinimizedToPiP: isMobilePlayerMinimizedToPiP,
                    prepare: launch.prepare,
                    state: appState,
                    close: {
                        isMobilePlayerMinimizedToPiP = false
                        mobileLaunch = nil
                        launchMusicMode = false
                    },
                    player: playbackView
                )
                .id(launch.id)
                .ignoresSafeArea()
                .opacity(isMobilePlayerMinimizedToPiP ? 0.01 : 1.0)
                .allowsHitTesting(!isMobilePlayerMinimizedToPiP)
                .accessibilityHidden(isMobilePlayerMinimizedToPiP)
                .accessibilityAddTraits(isMobilePlayerMinimizedToPiP ? [] : .isModal)
                .zIndex(isMobilePlayerMinimizedToPiP ? 0 : 10)
            }
        }
        .environment(\.locale, Locale(identifier: language))
        .preferredColorScheme(.dark)
        .tint(theme.accent)
    }

    private var mobileRootWithLifecycle: some View {
        mobileRootStage
            .task(id: [metadataLanguage, artworkLanguage]) {
                guard appState.hasCompletedInitialSourceLoad else { return }
                await appState.refreshMediaLanguages()
            }
            .onChange(of: language) { _, _ in Task { await appState.refreshGallery(); await appState.refreshMetadataCacheSummary() } }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    appState.flushPendingPersistenceAndSync()
                    #if os(iOS) && canImport(BackgroundTasks)
                    if phase == .background {
                        OrbirayBackgroundRefreshManager.shared.scheduleNextRefresh()
                    }
                    #endif
                }
            }
            #if os(iOS) && canImport(BackgroundTasks)
            .onAppear {
                OrbirayBackgroundRefreshManager.shared.setRefreshHandler { [weak appState] in
                    await appState?.refreshGallery(triggerBackfill: false)
                }
            }
            #endif
            .onChange(of: appState.activeGallerySourceKeys) { previous, keys in
                if let item = selectedGallery, !keys.contains(item.title.sourceKey) { selectedGallery = nil }
                if let item = searchSelection, !keys.contains(item.title.sourceKey) { searchSelection = nil }
                let removedSource = previous.contains { !keys.contains($0) }
                if removedSource && !homePath.isEmpty {
                    homePath = NavigationPath()
                }
            }
            .onChange(of: mobileLaunch?.id) { _, _ in
                isMobilePlayerMinimizedToPiP = false
            }
            .onReceive(NotificationCenter.default.publisher(for: .orbirayPiPDidStart)) { note in
                guard let launch = mobileLaunch else { return }
                if let sid = note.object as? UUID, sid != launch.id { return }
                withAnimation(.easeOut(duration: 0.22)) {
                    isMobilePlayerMinimizedToPiP = true
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .orbirayPiPRestoreUserInterface)) { note in
                guard let launch = mobileLaunch else { return }
                if let sid = note.object as? UUID, sid != launch.id { return }
                dismissMobileKeyboardAndModals()
                withAnimation(.easeOut(duration: 0.20)) {
                    isMobilePlayerMinimizedToPiP = false
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .orbirayPiPDidStopWithoutRestore)) { note in
                guard let launch = mobileLaunch else { return }
                if let sid = note.object as? UUID, sid != launch.id { return }
                isMobilePlayerMinimizedToPiP = false
                mobileLaunch = nil
                launchMusicMode = false
            }
    }

    private var mobileRootWithEcosystem: some View {
        mobileRootWithLifecycle
            .sheet(isPresented: $showOpenURLSheet, onDismiss: {
                if let nextLaunch = pendingMobileLaunch {
                    pendingMobileLaunch = nil
                    presentMobileLaunch(nextLaunch, musicMode: launchMusicMode)
                }
            }) {
                OpenNetworkStreamSheet(
                    onPlayResolved: { url, title, headers, ext, music, _, subs in
                        launchMusicMode = music
                        pendingMobileLaunch = MobileLaunch(title: title, sourceKey: nil, files: [], selected: 0, autoPlayNext: false) { _ in
                            appState.makeDirectStreamLaunchRequest(
                                url: url,
                                title: title,
                                headers: headers,
                                hintsExtension: ext,
                                subtitleURLs: subs
                            )
                        }
                    },
                    onClose: { showOpenURLSheet = false }
                )
            }
            .onOpenURL { url in
                handleMobileIncomingURL(url)
            }
            #if canImport(CoreSpotlight) && (os(iOS) || os(macOS))
            .onContinueUserActivity(CSSearchableItemActionType) { activity in
                if let titleID = OrbiraySpotlightIndexer.titleID(from: activity) {
                    openTitleByID(titleID)
                }
            }
            #endif
            .onReceive(NotificationCenter.default.publisher(for: .orbirayEcosystemResumeWatching)) { _ in
                resumeMostRecentWatching()
            }
            .onReceive(NotificationCenter.default.publisher(for: .orbirayEcosystemOpenSearch)) { note in
                selectedSection = .search
                if let query = note.object as? String {
                    searchText = query
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .orbirayEcosystemRefreshLibrary)) { _ in
                appState.rescanAll()
            }
            .onReceive(NotificationCenter.default.publisher(for: .orbirayEcosystemOpenTitle)) { note in
                if let titleID = note.object as? String {
                    openTitleByID(titleID)
                }
            }
    }

    private func handleMobileIncomingURL(_ url: URL) {
        if handleTitleDeepLinkIfMatched(url) { return }
        if url.scheme?.lowercased() == "orbiray" {
            guard let link = OrbirayDeepLink.parse(url) else { return }
            let fallbackTitle = link.targetURL.lastPathComponent
            let cleanTitle = link.title ?? ((fallbackTitle.isEmpty || fallbackTitle == "/") ? (link.targetURL.host ?? link.targetURL.absoluteString) : fallbackTitle)
            presentMobileLaunch(
                MobileLaunch(title: cleanTitle, sourceKey: nil, files: [], selected: 0, autoPlayNext: false) { _ in
                    if link.targetURL.isFileURL {
                        return appState.makeSecurityScopedLocalLaunchRequest(
                            url: link.targetURL,
                            title: cleanTitle,
                            startPosition: link.startSeconds
                        )
                    }
                    return appState.makeDirectStreamLaunchRequest(
                        url: link.targetURL,
                        title: cleanTitle,
                        startPosition: link.startSeconds
                    )
                },
                musicMode: link.musicMode
            )
        } else {
            presentMobileLaunch(
                MobileLaunch(title: url.deletingPathExtension().lastPathComponent, sourceKey: nil, files: [], selected: 0, autoPlayNext: false) { _ in
                    if url.isFileURL {
                        return appState.makeSecurityScopedLocalLaunchRequest(url: url)
                    }
                    return appState.makeDirectStreamLaunchRequest(url: url, title: url.lastPathComponent)
                },
                musicMode: false
            )
        }
    }
    #endif

    private func openTitleByID(_ titleID: String, season: Int? = nil, autoPlay: Bool = false) {
        guard let title = appState.galleryTitles.first(where: { $0.id == titleID }) else { return }
        selectedSection = .home
        let resolvedSeason = season ?? appState.watchingSeasons[title.id] ?? title.seasonNumbers.first
        let sel = GallerySelection(title: title, season: title.isSeries ? resolvedSeason : nil)
        #if os(macOS)
        selectedGallery = sel
        if autoPlay, let entry = appState.preferredFile(title, inSeason: sel.season) {
            let queue = galleryPlaybackQueue(for: title, startingWith: entry)
            playList(queue, selected: entry,
                     label: { $0.name },
                     autoPlayNext: title.isSeries || queue.count > 1,
                     error: { appState.lastPlaybackErrorMessage }) {
                await appState.prepareGalleryPlayback($0, sourceKey: title.sourceKey)
            }
        }
        #else
        if autoPlay, let entry = appState.preferredFile(title, inSeason: sel.season) {
            startGallery(title, file: entry)
        } else {
            homePath = NavigationPath()
            homePath.append(sel)
        }
        #endif
    }

    private func handleTitleDeepLinkIfMatched(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "orbiray",
              url.host?.lowercased() == "title" else {
            return false
        }
        let rawID = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let decodedID = rawID.removingPercentEncoding ?? rawID
        guard !decodedID.isEmpty else { return false }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let season = comps?.queryItems?.first(where: { $0.name == "season" })?.value.flatMap(Int.init)
        let autoPlay = comps?.queryItems?.first(where: { $0.name == "play" })?.value == "1"
        openTitleByID(decodedID, season: season, autoPlay: autoPlay)
        return true
    }

    private func resumeMostRecentWatching() {
        let candidate = appState.galleryTitles
            .filter { appState.watching[$0.id] != nil }
            .sorted { a, b in
                (appState.watchingUpdatedAt[a.id] ?? .distantPast) > (appState.watchingUpdatedAt[b.id] ?? .distantPast)
            }
            .first ?? appState.galleryTitles.first
        guard let title = candidate else { return }
        openTitleByID(title.id, season: appState.watchingSeasons[title.id], autoPlay: true)
    }

    private func playbackView(_ req: PlaybackLaunchRequest, onMusicModeChanged: ((Bool) -> Void)? = nil) -> some View {
        PlayerWindowView(
            launchRequest: req,
            preferNativeDolbyMode: appState.preferNativeDolbyMode,
            initialMusicMode: launchMusicMode,
            onMusicModeChanged: onMusicModeChanged,
            onPlaybackStarted: { _, pos, dur, sourceKey, relativePath in
                Task {
                    await appState.reportMediaServerPlaybackStarted(
                        sourceKey: sourceKey,
                        relativePath: relativePath,
                        positionSec: pos,
                        durationSec: dur
                    )
                }
            },
            onSaveProgress: { itemId, pos, dur, audio, sub, sourceKey, relativePath, isPaused, isStopped in
                Task {
                    await appState.savePlaybackProgress(
                        itemId: itemId,
                        positionSec: pos,
                        durationSec: dur,
                        selectedAudioTrack: audio,
                        selectedSubTrack: sub,
                        sourceKey: sourceKey,
                        relativePath: relativePath,
                        isPaused: isPaused,
                        isStopped: isStopped
                    )
                }
            },
            onSavePreference: { itemId, pref in
                appState.savePlaybackPreference(pref, for: itemId)
            },
            resolveHeaders: { sessionId in
                appState.playbackHeaders(for: sessionId)
            },
            resolveExternalSubtitles: { sessionId in
                await appState.playbackExternalSubtitles(for: sessionId)
            },
            resolveCachedOnlineSubtitles: { mediaKey in
                appState.cachedOnlineSubtitles(for: mediaKey)
            },
            onReleaseSession: { sessionId in
                await appState.releasePlaybackSession(id: sessionId)
            },
            onSearchOnlineSubtitles: { query, season, episode, languages in
                await appState.searchOnlineSubtitles(query: query, season: season, episode: episode, languages: languages)
            },
            onDownloadOnlineSubtitle: { result, mediaKey in
                try await appState.downloadOnlineSubtitle(result, mediaKey: mediaKey)
            },
            onDismiss: {
                #if os(macOS)
                finishPlayback()
                #else
                isMobilePlayerMinimizedToPiP = false
                mobileLaunch = nil
                launchMusicMode = false
                #endif
            }
        )
    }

    @ViewBuilder
    private var detailContent: some View {
        switch selectedSection ?? .home {
        case .home:
            NavigationStack {
                DetailSlide(visible: selectedGallery != nil, onExit: {
                    #if os(macOS)
                    guard !showingPlayer else { return }
                    #endif
                    selectedGallery = nil
                }) {
                    posterWallView
                } detail: {
                    if let gallery = selectedGallery {
                        galleryDetail(gallery)
                    }
                }
            }
        case .files:
            NavigationStack { filesView }
        case .search:
            searchView
        case .settings:
            NavigationStack { settingsView }
        }
    }

    private var filesView: some View {
        let _ = appState.progressVersion
        return filesContent
            .environment(\.scanningArtwork, !appState.scanningNetworkSourceIDs.isEmpty)
            .environment(\.directoryCacheVersion, appState.directoryCacheVersion)
    }

    @ViewBuilder private var filesContent: some View {
        if appState.browsingFolder != nil {
            fileBrowserView
        } else {
            mediaSourcesView
        }
    }

    private var searchView: some View {
        SearchTabContainerView(
            titles: appState.galleryTitles,
            searchText: $searchText,
            searchSort: $searchSort,
            scope: $searchScope,
            selection: $searchSelection,
            watching: appState.cardWatching,
            unwatchedCounts: appState.seasonUnwatchedCounts,
            watchedTitleIDs: appState.watchedTitleIDs,
            watchedCardIDs: appState.watchedCardIDs,
            bookmarkedIDs: appState.bookmarkedTitleIDs,
            favoritedIDs: appState.favoritedTitleIDs,
            progressVersion: appState.progressVersion,
            isPlayerActive: {
                #if os(macOS)
                showingPlayer
                #else
                mobileLaunch != nil && !isMobilePlayerMinimizedToPiP
                #endif
            }(),
            onPlay: { selection in
                let title = resolveLiveGalleryTitle(for: selection.title)
                guard let entry = appState.preferredFile(title, inSeason: selection.season) else { return }
                #if os(macOS)
                let queue = galleryPlaybackQueue(for: title, startingWith: entry)
                playList(queue, selected: entry,
                         label: { $0.name },
                         autoPlayNext: title.isSeries || queue.count > 1,
                         error: { appState.lastPlaybackErrorMessage }) {
                    await appState.prepareGalleryPlayback($0, sourceKey: title.sourceKey)
                }
                #else
                startGallery(title, file: entry)
                #endif
            },
            onToggleWatched: { selection, watched in
                toggleSelectionWatched(selection, watched: watched)
            },
            onClearContinueWatching: { title in
                appState.clearTitleFromContinueWatching(title)
            },
            onToggleBookmarked: { title, value in
                appState.setTitleBookmarked(value, titleId: title.id)
            },
            onToggleFavorited: { title, value in
                appState.setTitleFavorited(value, titleId: title.id)
            },
            detailBuilder: { galleryDetail($0, search: true) }
        )
    }

    private var posterWallView: some View {
        Group {
        #if os(iOS)
        PhoneHome(items: appState.galleryTitles, watching: appState.watching,
                  watchingUpdatedAt: appState.watchingUpdatedAt, watchingCaptions: appState.watchingEpisodeCaption,
                  watchingSeasons: appState.watchingSeasons, seasonWatching: appState.cardWatching,
                  unwatchedCounts: appState.unwatchedCounts, seasonUnwatchedCounts: appState.seasonUnwatchedCounts,
                  watchedTitleIDs: appState.watchedTitleIDs, watchedCardIDs: appState.watchedCardIDs,
                  bookmarkedIDs: appState.bookmarkedTitleIDs, favoritedIDs: appState.favoritedTitleIDs,
                  isObscured: !homePath.isEmpty || (mobileLaunch != nil && !isMobilePlayerMinimizedToPiP),
                  isBootstrapping: appState.isBootstrappingLibrary,
                  scanning: !appState.scanningNetworkSourceIDs.isEmpty, error: appState.libraryErrorMessage,
                  open: { homePath.append($0) }, play: { selection in
            guard let entry = appState.preferredFile(selection.title, inSeason: selection.season) else { return }
            startGallery(selection.title, file: entry)
        },
                  onToggleWatched: { selection, watched in toggleSelectionWatched(selection, watched: watched) },
                  onClearContinueWatching: { title in appState.clearTitleFromContinueWatching(title) },
                  onToggleBookmarked: { title, value in appState.setTitleBookmarked(value, titleId: title.id) },
                  onToggleFavorited: { title, value in appState.setTitleFavorited(value, titleId: title.id) },
                  files: { selectedSection = .files }, refresh: { appState.rescanAll() })
        #else
        PosterWallView(
            isLoading: !appState.scanningNetworkSourceIDs.isEmpty,
            isBootstrapping: appState.isBootstrappingLibrary,
            isObscured: {
                #if os(macOS)
                selectedGallery != nil
                #else
                !homePath.isEmpty || (mobileLaunch != nil && !isMobilePlayerMinimizedToPiP)
                #endif
            }(),
            watching: appState.watching,
            watchingUpdatedAt: appState.watchingUpdatedAt,
            watchingCaptions: appState.watchingEpisodeCaption,
            watchingSeasons: appState.watchingSeasons,
            seasonWatching: appState.cardWatching,
            unwatchedCounts: appState.unwatchedCounts,
            seasonUnwatchedCounts: appState.seasonUnwatchedCounts,
            watchedTitleIDs: appState.watchedTitleIDs,
            watchedCardIDs: appState.watchedCardIDs,
            bookmarkedIDs: appState.bookmarkedTitleIDs,
            favoritedIDs: appState.favoritedTitleIDs,
            errorMessage: appState.libraryErrorMessage,
            authPromptMessage: appState.needsTMDBKeychainAuthorization
                ? uiText("macOS 钥匙串需要授权访问已保存的 TMDB 密钥，授权后将自动把英文片名和简介补齐为所选语言。", "Allow Keychain access to your saved TMDB key to sync localized metadata and posters.")
                : nil,
            onAuthorizeMetadataKey: appState.needsTMDBKeychainAuthorization
                ? { appState.retryTMDBKeychainAuthorizationAndBackfill() }
                : nil,
            gallery: appState.galleryTitles,
            onSelectGallery: {
                #if os(macOS)
                selectedGallery = $0
                #else
                homePath.append($0)
                #endif
            },
            onPlayGallery: { selection in
                let title = resolveLiveGalleryTitle(for: selection.title)
                guard let entry = appState.preferredFile(title, inSeason: selection.season) else { return }
                #if os(macOS)
                let queue = galleryPlaybackQueue(for: title, startingWith: entry)
                playList(queue, selected: entry,
                         label: { $0.name },
                         autoPlayNext: title.isSeries || queue.count > 1,
                         error: { appState.lastPlaybackErrorMessage }) {
                    await appState.prepareGalleryPlayback($0, sourceKey: title.sourceKey)
                }
                #else
                startGallery(title, file: entry)
                #endif
            },
            onToggleWatched: { selection, watched in
                toggleSelectionWatched(selection, watched: watched)
            },
            onClearContinueWatching: { title in
                appState.clearTitleFromContinueWatching(title)
            },
            onToggleBookmarked: { title, value in
                appState.setTitleBookmarked(value, titleId: title.id)
            },
            onToggleFavorited: { title, value in
                appState.setTitleFavorited(value, titleId: title.id)
            },
            onBrowseSources: { selectedSection = .files },
            onOpenLocalFile: {
                #if os(macOS)
                openLocalVideoInLightMode()
                #endif
            },
            onRefresh: { appState.rescanAll() }
        )
        #endif
        }
        .task {
            guard !didInitializeHome else { return }
            didInitializeHome = true
            if appState.hasCompletedInitialSourceLoad && appState.galleryTitles.isEmpty {
                await appState.refreshGallery()
            }
            appState.startPeriodicLibraryScan()
        }
        #if !os(macOS)
        .navigationDestination(for: GallerySelection.self) { galleryDetail($0) }
        #endif
    }

    private func resolveLiveGalleryTitle(for snapshot: GalleryTitle) -> GalleryTitle {
        if let exact = appState.galleryTitles.first(where: { $0.id == snapshot.id }) {
            return exact
        }
        let snapshotPaths = Set(snapshot.seasons.values.flatMap { $0.map(\.relativePath) })
        if !snapshotPaths.isEmpty,
           let matched = appState.galleryTitles.first(where: { candidate in
               candidate.sourceKey == snapshot.sourceKey &&
               candidate.seasons.values.contains { entries in
                   entries.contains { snapshotPaths.contains($0.relativePath) }
               }
           }) {
            return matched
        }
        return snapshot
    }

    private func galleryDetail(_ selection: GallerySelection, search: Bool = false) -> some View {
        let _ = appState.progressVersion
        let item = resolveLiveGalleryTitle(for: selection.title)
        let recommended = appState.preferredSelection(item, inSeason: selection.season)
        let resolvedSeason = selection.season ?? recommended?.season ?? item.seasonNumbers.first
        return GalleryDetail(
            item: item,
            onBack: {
                if search {
                    searchSelection = nil
                } else {
                    #if os(macOS)
                    selectedGallery = nil
                    #else
                    if !homePath.isEmpty { homePath.removeLast() }
                    #endif
                }
            },
            initialSeason: resolvedSeason,
            initialEntry: recommended?.entry,
            entryForSeason: { season in
                appState.preferredFile(item, inSeason: season)
            },
            play: { entry in
                #if os(macOS)
                let queue = galleryPlaybackQueue(for: item, startingWith: entry)
                playList(queue, selected: entry,
                         label: { $0.name },
                         autoPlayNext: item.isSeries || queue.count > 1,
                         error: { appState.lastPlaybackErrorMessage }) {
                    await appState.prepareGalleryPlayback($0, sourceKey: item.sourceKey)
                }
                #else
                startGallery(item, file: entry)
                #endif
                return true
            },
            playFromBeginning: { entry in
                #if os(macOS)
                let queue = galleryPlaybackQueue(for: item, startingWith: entry)
                let fromStart = OneShotFlag(true)
                playList(queue, selected: entry,
                         label: { $0.name },
                         autoPlayNext: item.isSeries || queue.count > 1,
                         error: { appState.lastPlaybackErrorMessage }) { chosen in
                    let restart = chosen.id == entry.id && fromStart.isPending
                    let req = await appState.prepareGalleryPlayback(chosen, sourceKey: item.sourceKey, startFromBeginning: restart)
                    if req != nil || chosen.id != entry.id {
                        fromStart.markConsumed()
                    }
                    return req
                }
                #else
                startGallery(item, file: entry, startFromBeginning: true)
                #endif
                return true
            },
            load: { await appState.galleryMetadata($0, sourceKey: item.sourceKey) },
            still: {
                await appState.loadEpisodeStillData(for: $0, season: $1, episode: $2, stillURLString: $3, showIdentity: $4)
            },
            entryProgress: { entry in
                appState.entryProgressSnapshot(sourceKey: item.sourceKey, entry: entry)
            },
            isEntryWatched: { entry in
                appState.isEpisodeWatched(sourceKey: item.sourceKey, entry: entry)
            },
            onToggleWatched: { entry, watched in
                appState.setEpisodeWatched(watched, sourceKey: item.sourceKey, entry: entry)
            },
            onSetSeasonWatched: { seasonNum, watched in
                appState.setSeasonWatched(watched, title: item, season: seasonNum)
            },
            isBookmarked: appState.isTitleBookmarked(item.id),
            onToggleBookmarked: { value in
                appState.setTitleBookmarked(value, titleId: item.id)
            },
            isFavorited: appState.isTitleFavorited(item.id),
            onToggleFavorited: { value in
                appState.setTitleFavorited(value, titleId: item.id)
            },
            offlineStatus: OfflineDownloadEngine.isPermanentDownloadSupported ? { entry in
                appState.offlineBadgeState(sourceKey: item.sourceKey, entry: entry)
            } : nil,
            onToggleOfflineDownload: OfflineDownloadEngine.isPermanentDownloadSupported ? { entry in
                appState.toggleOfflineDownload(sourceKey: item.sourceKey, entry: entry, title: item.title)
            } : nil,
            onSearchMetadataCandidates: { keyword, filter in
                await appState.searchMetadataCandidates(keyword: keyword, mediaTypeFilter: filter)
            },
            onApplyMetadataCandidate: { candidate, entry in
                await appState.applyMetadataCandidate(candidate, forGalleryTitle: item, entry: entry)
            },
            onInvalidateMetadata: { entry in
                await appState.invalidateMetadataCache(forGalleryTitle: item, entry: entry)
            },
            onSelectCastMember: { actorName in
                triggerCastSearch(actorName)
            }
        )
        .id(selection.id)
    }

    private var mediaSourcesView: some View {
        MediaSourcesView(
            sources: appState.sourceRows,
            networkSources: appState.networkSources,
            networkScanSummaries: appState.networkScanSummaries,
            scanningNetworkSourceIDs: appState.scanningNetworkSourceIDs,
            isBusy: appState.isSourcesBusy,
            statusMessage: appState.sourcesStatusMessage,
            errorMessage: appState.sourcesErrorMessage,
            activeNetworkSource: appState.activeNetworkSource,
            remoteBreadcrumbs: appState.remoteBrowserBreadcrumbs,
            remoteEntries: appState.remoteBrowserEntries,
            isRemoteLoading: appState.isRemoteBrowserLoading,
            remoteErrorMessage: appState.remoteBrowserErrorMessage,
            hasSavedSecret: { sourceId in
                appState.hasSavedNetworkSecret(for: sourceId)
            },
            onOpenLocalFolder: { id in Task { await appState.browseFolder(id) } },
            onAddLocalFolder: {
                #if os(iOS)
                rebindingID = nil
                choosingFolder = true
                #elseif os(macOS)
                pickAndAddLocalFolderSource()
                #endif
            },
            onScanSource: { sourceId in
                appState.scheduleScan(sourceId)
            },
            onRebindSource: { sourceId in
                #if os(iOS)
                rebindingID = sourceId
                choosingFolder = true
                #elseif os(macOS)
                pickAndRebindLocalFolder(sourceId: sourceId)
                #endif
            },
            onDeleteSource: { sourceId in
                Task { await appState.deleteSource(sourceId: sourceId) }
            },
            onSaveNetworkSource: { config, secret, keepExisting in
                Task {
                    await appState.saveNetworkSource(config, secret: secret, keepExistingSecretIfEmpty: keepExisting)
                }
            },
            onDeleteNetworkSource: { id in
                Task { await appState.deleteNetworkSource(id: id) }
            },
            onConnectNetworkSource: { source in
                Task { await appState.openNetworkSource(source) }
            },
            onScanNetworkSource: { sourceId in
                appState.scheduleScan(sourceId)
            },
            onOpenRemoteDirectory: { entry in
                appState.beginOpenRemoteSubdirectory(entry)
            },
            onPlayRemoteEntry: { entry in
                let resolved = filePlaybackQueue(for: entry, in: appState.remoteBrowserEntries)
                #if os(macOS)
                playList(resolved.queue, selected: entry,
                         label: { $0.name },
                         autoPlayNext: resolved.allowAutoNext,
                         error: { appState.lastPlaybackErrorMessage }) {
                    await appState.prepareRemotePlaybackRequest(for: $0)
                }
                #else
                startPlayback(entry, files: resolved.queue, sourceKey: appState.activeNetworkSource.map(GalleryTitle.key), autoPlayNext: resolved.allowAutoNext) { await appState.prepareRemotePlaybackRequest(for: $0) }
                #endif
            },
            onPlayRemoteFromBeginning: { entry in
                let resolved = filePlaybackQueue(for: entry, in: appState.remoteBrowserEntries)
                let fromStart = OneShotFlag(true)
                #if os(macOS)
                playList(resolved.queue, selected: entry,
                         label: { $0.name },
                         autoPlayNext: resolved.allowAutoNext,
                         error: { appState.lastPlaybackErrorMessage }) { chosen in
                    let restart = chosen.id == entry.id && fromStart.isPending
                    let req = await appState.prepareRemotePlaybackRequest(for: chosen, startFromBeginning: restart)
                    if req != nil || chosen.id != entry.id {
                        fromStart.markConsumed()
                    }
                    return req
                }
                #else
                startPlayback(entry, files: resolved.queue, sourceKey: appState.activeNetworkSource.map(GalleryTitle.key), autoPlayNext: resolved.allowAutoNext) { chosen in
                    let restart = chosen.id == entry.id && fromStart.isPending
                    let req = await appState.prepareRemotePlaybackRequest(for: chosen, startFromBeginning: restart)
                    if req != nil || chosen.id != entry.id {
                        fromStart.markConsumed()
                    }
                    return req
                }
                #endif
            },
            onNavigateRemoteUp: {
                appState.beginNavigateRemoteUp()
            },
            onSelectRemoteBreadcrumb: { idx in
                appState.beginNavigateRemoteBreadcrumb(index: idx)
            },
            onRefreshRemoteDirectory: {
                Task { await appState.refreshRemoteDirectory() }
            },
            onReloadRemoteForLayoutChange: {
                Task { await appState.reloadRemoteDirectoryForLayoutChange() }
            },
            onCloseRemoteBrowser: {
                Task { await appState.closeRemoteBrowser() }
            },
            onLoadRemoteEntryMetadata: { entry, siblings in
                await appState.loadRemoteEntryDetailMetadata(for: entry, siblings: siblings)
            },
            onLoadSiblingPoster: { entry in
                await appState.loadSiblingPosterData(for: entry)
            },
            onLoadCardInfo: { entry in
                await appState.loadRemoteFolderCardInfo(for: entry)
            },
            onLoadEpisodeStill: { entry, season, episode, stillURL, showIdentity in
                await appState.loadEpisodeStillData(for: entry, season: season, episode: episode, stillURLString: stillURL, showIdentity: showIdentity)
            },
            onSearchMetadataCandidates: { keyword, filter in
                await appState.searchMetadataCandidates(keyword: keyword, mediaTypeFilter: filter)
            },
            onApplyMetadataCandidate: { candidate, entry in
                await appState.applyMetadataCandidate(candidate, for: entry, remote: true)
            },
            onInvalidateMetadata: { entry in
                await appState.invalidateMetadataCache(for: entry, remote: true)
            },
            isRemoteEntryWatched: { entry in
                guard let source = appState.activeNetworkSource else { return false }
                return appState.isEpisodeWatched(sourceKey: GalleryTitle.key(source), entry: entry)
            },
            onToggleRemoteWatched: { entry, watched in
                guard let source = appState.activeNetworkSource else { return }
                appState.setEpisodeWatched(watched, sourceKey: GalleryTitle.key(source), entry: entry)
            },
            isRemoteEntryBookmarked: { entry in
                guard let source = appState.activeNetworkSource else { return false }
                let titleId = appState.galleryTitleID(sourceKey: GalleryTitle.key(source), entry: entry)
                return appState.isTitleBookmarked(titleId)
            },
            onToggleRemoteBookmarked: { entry, value in
                guard let source = appState.activeNetworkSource else { return }
                let titleId = appState.galleryTitleID(sourceKey: GalleryTitle.key(source), entry: entry)
                appState.setTitleBookmarked(value, titleId: titleId)
            },
            isRemoteEntryFavorited: { entry in
                guard let source = appState.activeNetworkSource else { return false }
                let titleId = appState.galleryTitleID(sourceKey: GalleryTitle.key(source), entry: entry)
                return appState.isTitleFavorited(titleId)
            },
            onToggleRemoteFavorited: { entry, value in
                guard let source = appState.activeNetworkSource else { return }
                let titleId = appState.galleryTitleID(sourceKey: GalleryTitle.key(source), entry: entry)
                appState.setTitleFavorited(value, titleId: titleId)
            },
            remoteOfflineStatus: OfflineDownloadEngine.isPermanentDownloadSupported ? { entry in
                guard let source = appState.activeNetworkSource else { return nil }
                return appState.offlineBadgeState(sourceKey: GalleryTitle.key(source), entry: entry)
            } : nil,
            onToggleRemoteOfflineDownload: OfflineDownloadEngine.isPermanentDownloadSupported ? { entry in
                guard let source = appState.activeNetworkSource else { return }
                appState.toggleOfflineDownload(sourceKey: GalleryTitle.key(source), entry: entry, title: entry.name)
            } : nil,
            remoteEntryProgress: { entry in
                guard let source = appState.activeNetworkSource else { return nil }
                return appState.entryProgressSnapshot(sourceKey: GalleryTitle.key(source), entry: entry)
            },
            onRescanRemoteFolder: { folder in
                Task { await appState.rescanSingleFolder(folderPath: folder.relativePath, remote: true) }
            },
            onSelectCastMember: { actorName in
                triggerCastSearch(actorName)
            },
            onRenameRemoteEntry: { entry, newName in
                await appState.renameRemoteEntry(entry, newName: newName)
            },
            onDeleteRemoteEntry: { entry in
                await appState.deleteRemoteEntry(entry)
            }
        )
        .task {
            guard !appState.hasCompletedInitialSourceLoad else { return }
            await appState.reloadNetworkSources()
            await appState.refreshSources()
        }
        #if os(iOS)
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                Task {
                    if let id = rebindingID { await appState.rebindLocalFolder(sourceId: id, folderURL: url) }
                    else { await appState.addLocalFolderSource(folderURL: url) }
                }
            case .failure(let error): appState.sourcesErrorMessage = error.localizedDescription
            }
        }
        #endif
    }

    private var fileBrowserView: some View {
        FileBrowserView(
            title: appState.browsingFolder?.name ?? uiText("文件"),
            entries: appState.browserEntries,
            currentPath: appState.currentBrowserPath,
            breadcrumbs: appState.browserBreadcrumbs,
            isLoading: appState.isLoadingBrowser,
            errorMessage: appState.browserErrorMessage,
            onOpenDirectory: appState.openBrowserDirectory,
            onNavigateUp: appState.navigateBrowserUp,
            onCloseRoot: { appState.closeFolder() },
            onRefresh: { Task { await appState.reloadBrowser() } },
            onSelectBreadcrumb: { path in appState.navigateBrowserToPath(path) },
            onSelectBreadcrumbIndex: { idx in appState.navigateBrowserBreadcrumb(index: idx) },
            onRescanFolder: { folder in
                Task { await appState.rescanSingleFolder(folderPath: folder.relativePath, remote: false) }
            },
            onReloadForLayoutChange: { Task { await appState.reloadBrowser() } },
            onPlayFile: { entry in
                guard let source = appState.browsingFolder else { return }
                let key = GalleryTitle.key(source)
                let resolved = filePlaybackQueue(for: entry, in: appState.browserEntries)
                #if os(macOS)
                playList(resolved.queue, selected: entry, label: { $0.name }, autoPlayNext: resolved.allowAutoNext, error: { appState.lastPlaybackErrorMessage }) {
                    await appState.prepareGalleryPlayback($0, sourceKey: key)
                }
                #else
                startPlayback(entry, files: resolved.queue, sourceKey: key, autoPlayNext: resolved.allowAutoNext) { await appState.prepareGalleryPlayback($0, sourceKey: key) }
                #endif
            },
            onPlayFromBeginning: { entry in
                guard let source = appState.browsingFolder else { return }
                let key = GalleryTitle.key(source)
                let resolved = filePlaybackQueue(for: entry, in: appState.browserEntries)
                let fromStart = OneShotFlag(true)
                #if os(macOS)
                playList(resolved.queue, selected: entry, label: { $0.name }, autoPlayNext: resolved.allowAutoNext, error: { appState.lastPlaybackErrorMessage }) { chosen in
                    let restart = chosen.id == entry.id && fromStart.isPending
                    let req = await appState.prepareGalleryPlayback(chosen, sourceKey: key, startFromBeginning: restart)
                    if req != nil || chosen.id != entry.id {
                        fromStart.markConsumed()
                    }
                    return req
                }
                #else
                startPlayback(entry, files: resolved.queue, sourceKey: key, autoPlayNext: resolved.allowAutoNext) { chosen in
                    let restart = chosen.id == entry.id && fromStart.isPending
                    let req = await appState.prepareGalleryPlayback(chosen, sourceKey: key, startFromBeginning: restart)
                    if req != nil || chosen.id != entry.id {
                        fromStart.markConsumed()
                    }
                    return req
                }
                #endif
            },
            onLoadEntryMetadata: { entry, siblings in
                await appState.loadLocalEntryDetailMetadata(for: entry, siblings: siblings)
            },
            onLoadSiblingPoster: { entry in
                await appState.loadSiblingPosterData(for: entry)
            },
            onLoadCardInfo: { entry in
                await appState.loadLocalFolderCardInfo(for: entry)
            },
            onLoadEpisodeStill: { entry, season, episode, stillURL, showIdentity in
                await appState.loadEpisodeStillData(for: entry, season: season, episode: episode, stillURLString: stillURL, showIdentity: showIdentity)
            },
            onSearchMetadataCandidates: { keyword, filter in
                await appState.searchMetadataCandidates(keyword: keyword, mediaTypeFilter: filter)
            },
            onApplyMetadataCandidate: { candidate, entry in
                await appState.applyMetadataCandidate(candidate, for: entry, remote: false)
            },
            onInvalidateMetadata: { entry in
                await appState.invalidateMetadataCache(for: entry, remote: false)
            },
            entryProgress: { entry in
                guard let source = appState.browsingFolder else { return nil }
                return appState.entryProgressSnapshot(sourceKey: GalleryTitle.key(source), entry: entry)
            },
            isEntryWatched: { entry in
                guard let source = appState.browsingFolder else { return false }
                return appState.isEpisodeWatched(sourceKey: GalleryTitle.key(source), entry: entry)
            },
            onToggleWatched: { entry, watched in
                guard let source = appState.browsingFolder else { return }
                appState.setEpisodeWatched(watched, sourceKey: GalleryTitle.key(source), entry: entry)
            },
            isEntryBookmarked: { entry in
                guard let source = appState.browsingFolder else { return false }
                let titleId = appState.galleryTitleID(sourceKey: GalleryTitle.key(source), entry: entry)
                return appState.isTitleBookmarked(titleId)
            },
            onToggleBookmarked: { entry, value in
                guard let source = appState.browsingFolder else { return }
                let titleId = appState.galleryTitleID(sourceKey: GalleryTitle.key(source), entry: entry)
                appState.setTitleBookmarked(value, titleId: titleId)
            },
            isEntryFavorited: { entry in
                guard let source = appState.browsingFolder else { return false }
                let titleId = appState.galleryTitleID(sourceKey: GalleryTitle.key(source), entry: entry)
                return appState.isTitleFavorited(titleId)
            },
            onToggleFavorited: { entry, value in
                guard let source = appState.browsingFolder else { return }
                let titleId = appState.galleryTitleID(sourceKey: GalleryTitle.key(source), entry: entry)
                appState.setTitleFavorited(value, titleId: titleId)
            },
            onSelectCastMember: { actorName in
                triggerCastSearch(actorName)
            },
            sourceKey: appState.browsingFolder.map(GalleryTitle.key),
            onRenameEntry: { entry, newName in
                await appState.renameLocalEntry(entry, newName: newName)
            },
            onDeleteEntry: { entry in
                await appState.deleteLocalEntry(entry)
            }
        )
        .task { await appState.reloadBrowser() }
    }

    private var settingsView: some View {
        SettingsView(
            preferNativeDolbyMode: $appState.preferNativeDolbyMode,
            mpvAvailable: appState.libraryPlayerController.mpvBackend.isAvailable,
            hasSavedTMDBAPIKey: appState.hasSavedTMDBAPIKey,
            metadataCacheSummary: appState.metadataCacheSummary,
            onSaveTMDBAPIKey: { key in
                appState.saveTMDBAPIKey(key)
            },
            onClearTMDBAPIKey: {
                appState.clearTMDBAPIKey()
            },
            onClearMetadataCache: {
                Task { await appState.clearMetadataCache() }
            },
            metadataBackfillStatus: appState.metadataBackfillStatus,
            onRetryTMDBAuthorization: {
                appState.retryTMDBKeychainAuthorizationAndBackfill()
            },
            hasSavedOpenSubtitlesKey: appState.hasSavedOpenSubtitlesKey,
            onSaveOpenSubtitlesKey: { key in
                appState.saveOpenSubtitlesAPIKey(key)
            },
            onClearOpenSubtitlesKey: {
                appState.clearOpenSubtitlesAPIKey()
            },
            onlineSubtitleCacheSummary: appState.onlineSubtitleCacheSummary,
            onClearOnlineSubtitleCache: {
                Task { await appState.clearOnlineSubtitleCache() }
            },
            offlineDownloads: appState.offlineDownloads,
            offlineStorageSummary: appState.offlineStorageSummary,
            onPauseOfflineDownload: { id in
                appState.pauseOfflineDownload(id: id)
            },
            onResumeOfflineDownload: { item in
                appState.resumeOfflineDownload(item)
            },
            onDeleteOfflineDownload: { id in
                appState.deleteOfflineDownload(id: id)
            },
            onPlayOfflineDownload: { item in
                #if os(macOS)
                playList([item], selected: item, label: { $0.title }, error: { appState.lastPlaybackErrorMessage }) {
                    await appState.prepareOfflinePlayback($0)
                }
                #elseif os(iOS)
                let entry = VFSEntry(name: item.filename, relativePath: item.relativePath, isDirectory: false, size: item.totalBytes)
                startPlayback(entry, files: [entry], title: item.title, sourceKey: item.sourceKey) { _ in
                    await appState.prepareOfflinePlayback(item)
                }
                #endif
            },
            iCloudSyncEnabled: $appState.iCloudSyncEnabled,
            iCloudAvailability: appState.iCloudAvailability,
            mediaServerSyncEnabled: $appState.mediaServerSyncEnabled,
            syncStatusMessage: appState.syncStatusMessage,
            onSyncNow: {
                appState.syncNow()
            },
            onOpenNetworkStreamURL: {
                showOpenURLSheet = true
            },
            onPlayHistoryItem: { item in
                guard let url = item.url else { return }
                #if os(macOS)
                if url.isFileURL {
                    openFile(url, startPosition: item.lastPosition, title: item.title)
                } else {
                    playDirectStream(url: url, title: item.title, startPosition: item.lastPosition)
                }
                #else
                presentMobileLaunch(
                    MobileLaunch(title: item.title, sourceKey: nil, files: [], selected: 0, autoPlayNext: false) { _ in
                        if url.isFileURL {
                            return appState.makeSecurityScopedLocalLaunchRequest(url: url, title: item.title, startPosition: item.lastPosition)
                        }
                        return appState.makeDirectStreamLaunchRequest(url: url, title: item.title, startPosition: item.lastPosition)
                    },
                    musicMode: false
                )
                #endif
            }
        )
        .onAppear {
            appState.refreshSavedTMDBKeyStatus()
            appState.refreshSavedOpenSubtitlesKeyStatus()
            Task {
                await appState.refreshOfflineDownloads()
                await appState.refreshOnlineSubtitleCacheSummary()
            }
        }
    }

    #if os(macOS)
    private func openLocalVideoInLightMode() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = uiText("选择视频文件、压缩包（ZIP/RAR/7z）、蓝光 ISO、BDMV 目录或 MPLS 播放列表")
        panel.allowedContentTypes = [.movie, .audiovisualContent, .audio, .folder, .zip] +
            ["iso", "bdmv", "mpls", "m3u", "m3u8", "cbz", "rar", "7z", "dnxhd", "dnxhr", "avs2", "vc1", "vvc", "266", "h266", "mkv", "m2ts", "flac", "opus", "ogg"].compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK, let url = panel.url {
            (externalOpen ?? openFile)(url)
        }
    }

    private func pickLocalFolderPanel(prompt: String) -> URL? {
        let panel = NSOpenPanel()
        panel.prompt = prompt
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func pickAndAddLocalFolderSource() {
        guard let folderURL = pickLocalFolderPanel(prompt: uiText("添加媒体源")) else { return }
        Task { await appState.addLocalFolderSource(folderURL: folderURL) }
    }

    private func pickAndRebindLocalFolder(sourceId: String) {
        guard let folderURL = pickLocalFolderPanel(prompt: uiText("重新映射目录")) else { return }
        Task { await appState.rebindLocalFolder(sourceId: sourceId, folderURL: folderURL) }
    }
    #endif
}

#if os(iOS)
/// 折叠屏外屏（Compact）显示底部原生 TabBar，内屏展开（Regular / iPhone Duo / iPad）自动切换自适应顶部栏 / 侧边栏。
private struct AdaptiveSidebarTabStyle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.tabViewStyle(.sidebarAdaptable)
        } else {
            content
        }
    }
}
#endif

/// 隔离搜索页状态与检索缓存：仅在搜索词、筛选、排序或片库变化时计算结果，避免在「主屏幕」「文件」「设置」页触发任何无效搜索重算。
private struct SearchTabContainerView<Detail: View>: View {
    let titles: [GalleryTitle]
    @Binding var searchText: String
    @Binding var searchSort: Int
    @Binding var scope: LibrarySearchScope
    @Binding var selection: GallerySelection?
    let watching: [String: Double]
    let unwatchedCounts: [String: Int]
    let watchedTitleIDs: Set<String>
    let watchedCardIDs: Set<String>
    let bookmarkedIDs: Set<String>
    let favoritedIDs: Set<String>
    let progressVersion: UInt64
    var isPlayerActive: Bool = false
    let onPlay: ((GallerySelection) -> Void)?
    let onToggleWatched: ((GallerySelection, Bool) -> Void)?
    let onClearContinueWatching: ((GalleryTitle) -> Void)?
    let onToggleBookmarked: ((GalleryTitle, Bool) -> Void)?
    let onToggleFavorited: ((GalleryTitle, Bool) -> Void)?
    let detailBuilder: (GallerySelection) -> Detail

    @State private var cachedResults: [GalleryDisplayItem] = []
    @State private var hasComputedInitial = false
    @State private var smartFilter = LibrarySmartFilter(name: "")
    @State private var pinnedNotice: String?
    @ObservedObject private var homeStore = HomeCustomizationStore.shared
    @AppStorage("search.recent") private var recentSearchesJSON = "[]"

    private var recentSearches: [String] {
        guard let data = recentSearchesJSON.data(using: .utf8),
              let arr = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return arr
    }

    private func recordRecentSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return }
        var list = recentSearches.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }
        list.insert(trimmed, at: 0)
        if list.count > 8 { list = Array(list.prefix(8)) }
        if let data = try? JSONEncoder().encode(list), let str = String(data: data, encoding: .utf8) {
            recentSearchesJSON = str
        }
    }

    private func clearRecentSearches() {
        recentSearchesJSON = "[]"
    }

    private func isUltraHD(_ item: GalleryDisplayItem) -> Bool {
        let entries = item.season.flatMap { item.title.seasons[$0] } ?? Array(item.title.seasons.values.joined())
        return entries.contains { entry in
            let parsed = VideoFilenameMetadataParser.parse(filename: entry.name)
            return parsed.resolution == "4K" || parsed.resolution == "8K" || parsed.hdrTag != nil
        }
    }

    private func recomputeResults() {
        var list = GalleryDisplayItem.search(in: titles, query: searchText, sort: searchSort)
        switch scope {
        case .all:
            break
        case .movies:
            list = list.filter { !$0.isSeries }
        case .shows:
            list = list.filter(\.isSeries)
        case .unwatched:
            list = list.filter { item in
                if item.isSeries {
                    if let count = unwatchedCounts[item.id] {
                        return count > 0
                    }
                    return !watchedCardIDs.contains(item.id)
                }
                return !watchedCardIDs.contains(item.id) && !watchedTitleIDs.contains(item.title.id)
            }
        case .ultraHD:
            list = list.filter(isUltraHD)
        }
        if !smartFilter.isEmptyCriteria {
            list = list.filter { item in
                smartFilter.matches(
                    item,
                    watching: watching,
                    unwatchedCounts: unwatchedCounts,
                    watchedTitleIDs: watchedTitleIDs,
                    watchedCardIDs: watchedCardIDs
                )
            }
        }
        cachedResults = list
        hasComputedInitial = true
    }

    private var hasActiveSmartFilters: Bool {
        !smartFilter.isEmptyCriteria || scope != .all
    }

    private func buildPinnableSmartFilter() -> LibrarySmartFilter {
        var combined = smartFilter
        switch scope {
        case .all: break
        case .movies: combined.mediaKind = .movies
        case .shows: combined.mediaKind = .shows
        case .unwatched: combined.watchStatus = .unwatched
        case .ultraHD: combined.resolutionTag = "4K"
        }
        var parts: [String] = []
        if scope != .all { parts.append(scope.label) }
        if let dec = combined.decade, !dec.isEmpty {
            parts.append(dec == "earlier" ? uiText("1990前", "Pre-1990") : dec)
        }
        if let res = combined.resolutionTag, !res.isEmpty, scope != .ultraHD { parts.append(res) }
        if combined.hdrOnly { parts.append("HDR") }
        if combined.atmosOrSurroundOnly { parts.append(uiText("环绕声", "Surround")) }
        if let cert = combined.contentRating, !cert.isEmpty { parts.append(cert) }
        if let minR = combined.minRating, minR > 0 { parts.append("★\(String(format: "%.1f+", minR))") }
        combined.id = "filter:" + parts.joined(separator: "|")
        combined.name = parts.isEmpty ? uiText("自定义筛选", "Smart Filter") : parts.joined(separator: " · ")
        return combined
    }

    private func pinCurrentFilterToHome() {
        let filter = buildPinnableSmartFilter()
        homeStore.pinSmartFilter(filter)
        pinnedNotice = uiText("已固定「\(filter.name)」到主屏幕", "Pinned \"\(filter.name)\" to Home")
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if pinnedNotice?.contains(filter.name) == true {
                pinnedNotice = nil
            }
        }
    }

    private var scopeAndRecentBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(LibrarySearchScope.allCases) { item in
                        let active = scope == item
                        #if os(tvOS)
                        Button(item.label) {
                            scope = item
                        }
                        .font(.caption.weight(active ? .semibold : .regular))
                        .buttonStyle(.bordered)
                        .tint(active ? Color.orbirayAccent : .white.opacity(0.6))
                        #else
                        Button(item.label) {
                            scope = item
                        }
                        .font(.caption.weight(active ? .semibold : .regular))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(active ? Color.orbirayAccent : Color.white.opacity(0.10), in: Capsule())
                        .foregroundStyle(active ? .white : .white.opacity(0.82))
                        .buttonStyle(.plain)
                        #endif
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 6)
            }
            // 多维智能筛选条：年代 / 分辨率 / HDR / 全景声与环绕声 / 内容分级 / 高分 + 一键固定到主屏幕
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Menu {
                        Button(uiText("全部年代", "Any Decade")) { smartFilter.decade = nil }
                        ForEach(["2020s", "2010s", "2000s", "1990s", "earlier"], id: \.self) { dec in
                            Button(dec == "earlier" ? uiText("1990 以前", "Pre-1990") : dec) {
                                smartFilter.decade = dec
                            }
                        }
                    } label: {
                        let label = smartFilter.decade.map { $0 == "earlier" ? uiText("1990前", "Pre-90s") : $0 } ?? uiText("年代", "Decade")
                        smartFilterChipLabel(label, active: smartFilter.decade != nil)
                    }

                    Menu {
                        Button(uiText("全部画质", "Any Resolution")) { smartFilter.resolutionTag = nil }
                        ForEach(["4K", "1080P", "720P"], id: \.self) { res in
                            Button(res) { smartFilter.resolutionTag = res }
                        }
                    } label: {
                        smartFilterChipLabel(smartFilter.resolutionTag ?? uiText("分辨率", "Resolution"), active: smartFilter.resolutionTag != nil)
                    }

                    Button {
                        smartFilter.hdrOnly.toggle()
                    } label: {
                        smartFilterChipLabel("HDR / DV", active: smartFilter.hdrOnly)
                    }
                    .buttonStyle(.plain)

                    Button {
                        smartFilter.atmosOrSurroundOnly.toggle()
                    } label: {
                        smartFilterChipLabel(uiText("Atmos / 环绕声", "Atmos / Surround"), active: smartFilter.atmosOrSurroundOnly)
                    }
                    .buttonStyle(.plain)

                    Menu {
                        Button(uiText("全部分级", "Any Rating")) { smartFilter.contentRating = nil }
                        ForEach(["G", "PG", "PG-13", "R", "TV-G", "TV-PG", "TV-14", "TV-MA"], id: \.self) { cert in
                            Button(cert) { smartFilter.contentRating = cert }
                        }
                    } label: {
                        smartFilterChipLabel(smartFilter.contentRating ?? uiText("分级", "Cert"), active: smartFilter.contentRating != nil)
                    }

                    Button {
                        smartFilter.minRating = (smartFilter.minRating ?? 0) >= 8.0 ? nil : 8.0
                    } label: {
                        smartFilterChipLabel("★ 8.0+", active: (smartFilter.minRating ?? 0) >= 8.0)
                    }
                    .buttonStyle(.plain)

                    if hasActiveSmartFilters {
                        Button {
                            pinCurrentFilterToHome()
                        } label: {
                            Label(uiText("固定到主屏幕", "Pin to Home"), systemImage: "pin.fill")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.orbirayAccent.opacity(0.24), in: Capsule())
                                .foregroundStyle(Color.orbirayAccent)
                        }
                        .buttonStyle(.plain)

                        Button {
                            scope = .all
                            smartFilter = LibrarySmartFilter(name: "")
                        } label: {
                            Text(uiText("重置", "Reset"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 6)
            }
            if let pinnedNotice {
                Text(pinnedNotice)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.orbirayAccent)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 4)
            }
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !recentSearches.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Text(uiText("最近搜索", "Recent"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        ForEach(recentSearches, id: \.self) { term in
                            #if os(tvOS)
                            Button(term) {
                                searchText = term
                            }
                            .font(.caption)
                            .buttonStyle(.bordered)
                            #else
                            Button(term) {
                                searchText = term
                            }
                            .font(.caption)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.08), in: Capsule())
                            .foregroundStyle(.white.opacity(0.85))
                            .buttonStyle(.plain)
                            #endif
                        }
                        #if os(tvOS)
                        Button(uiText("清除", "Clear"), action: clearRecentSearches)
                            .font(.caption2)
                            .buttonStyle(.bordered)
                            .tint(Color.orbirayAccent)
                        #else
                        Button(uiText("清除", "Clear"), action: clearRecentSearches)
                            .font(.caption2)
                            .foregroundStyle(Color.orbirayAccent)
                            .buttonStyle(.plain)
                        #endif
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 4)
                }
            }
        }
        .background(Color.black)
    }

    private var resultsContent: some View {
        VStack(spacing: 0) {
            scopeAndRecentBar
            LibraryResults(
                items: cachedResults,
                watching: watching,
                unwatchedCounts: unwatchedCounts,
                watchedTitleIDs: watchedTitleIDs,
                watchedCardIDs: watchedCardIDs,
                bookmarkedIDs: bookmarkedIDs,
                favoritedIDs: favoritedIDs,
                isObscured: selection != nil || isPlayerActive,
                open: {
                    recordRecentSearch(searchText)
                    selection = $0
                },
                play: onPlay,
                onToggleWatched: onToggleWatched,
                onClearContinueWatching: onClearContinueWatching,
                onToggleBookmarked: onToggleBookmarked,
                onToggleFavorited: onToggleFavorited
            )
        }
        .navigationTitle(uiText("搜索"))
        .searchable(text: $searchText, prompt: uiText("片名、演员、合集、文件名或类型", "Title, cast, collection, file, or genre"))
        .onSubmit(of: .search) {
            recordRecentSearch(searchText)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Picker(uiText("排序", "Sort"), selection: $searchSort) {
                        Text(uiText("默认", "Default")).tag(0)
                        Text(uiText("年份（新到旧）", "Year (Newest First)")).tag(1)
                        Text(uiText("年份（旧到新）", "Year (Oldest First)")).tag(2)
                        Text(uiText("评分（高到低）", "Rating (High to Low)")).tag(3)
                    }
                } label: {
                    Label(uiText("排序", "Sort"), systemImage: "arrow.up.arrow.down")
                }
            }
        }
    }

    var body: some View {
        let _ = progressVersion
        NavigationStack {
            resultsContent
                .navigationDestination(item: $selection) { active in
                    detailBuilder(active)
                        #if os(macOS)
                        .navigationBarBackButtonHidden(true)
                        .onExitCommand {
                            guard !isPlayerActive else { return }
                            selection = nil
                        }
                        #endif
                }
        }
        .onAppear {
            if !hasComputedInitial {
                recomputeResults()
            }
        }
        .onChange(of: titles) { _, _ in
            if hasComputedInitial { recomputeResults() }
        }
        .onChange(of: searchText) { _, _ in
            if hasComputedInitial { recomputeResults() }
        }
        .onChange(of: searchSort) { _, _ in
            if hasComputedInitial { recomputeResults() }
        }
        .onChange(of: scope) { _, _ in
            if hasComputedInitial { recomputeResults() }
        }
        .onChange(of: smartFilter) { _, _ in
            if hasComputedInitial { recomputeResults() }
        }
        .onChange(of: watchedCardIDs) { _, _ in
            if hasComputedInitial && (scope == .unwatched || smartFilter.watchStatus != .all) { recomputeResults() }
        }
        .onChange(of: watchedTitleIDs) { _, _ in
            if hasComputedInitial && (scope == .unwatched || smartFilter.watchStatus != .all) { recomputeResults() }
        }
        .onChange(of: unwatchedCounts) { _, _ in
            if hasComputedInitial && (scope == .unwatched || smartFilter.watchStatus != .all) { recomputeResults() }
        }
    }

    private func smartFilterChipLabel(_ text: String, active: Bool) -> some View {
        Text(text)
            .font(.caption2.weight(active ? .semibold : .regular))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(active ? Color.orbirayAccent : Color.white.opacity(0.08), in: Capsule())
            .foregroundStyle(active ? .white : .white.opacity(0.82))
    }
}

#if os(macOS)
private struct LibraryFullScreenToolbar: ViewModifier {
    let showingPlayer: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.windowToolbarFullScreenVisibility(showingPlayer ? .automatic : .visible)
        } else {
            content
        }
    }
}

private struct ExternalOpenKey: FocusedValueKey {
    typealias Value = (URL) -> Void
}

private extension FocusedValues {
    var externalOpen: ExternalOpenKey.Value? {
        get { self[ExternalOpenKey.self] }
        set { self[ExternalOpenKey.self] = newValue }
    }
}

private func adjacentVideo(_ file: URL, delta: Int) async -> URL? {
    await Task.detached(priority: .userInitiated) {
        let folder = file.deletingLastPathComponent()
        guard let items = try? FileManager.default.contentsOfDirectory(at: folder,
            includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { return nil }
        let videos = items.filter {
            VFSMimeType.videoExtensions.contains($0.pathExtension.lowercased()) &&
                (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard let index = videos.firstIndex(where: { $0.lastPathComponent == file.lastPathComponent }),
              videos.indices.contains(index + delta) else { return nil }
        return videos[index + delta]
    }.value
}

private struct ExternalVideo: View {
    var initialURL: URL? = nil
    @ObservedObject var appState: OrbirayAppState
    let preferNative: Bool
    var onSearchOnlineSubtitles: ((String, Int?, Int?, [String]) async -> OnlineSubtitleSearchReport)? = nil
    var onDownloadOnlineSubtitle: ((OnlineSubtitleResult, String) async throws -> URL)? = nil
    var resolveCachedOnlineSubtitles: ((String) -> [SubtitleChoice])? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @AppStorage(AppLanguage.key) private var language = "zh-Hans"
    @ObservedObject private var theme = OrbirayTheme.shared
    @StateObject private var sizing = PlaybackWindowSizing()
    @StateObject private var queue = EditablePlaylistQueue()
    @State private var request: PlaybackLaunchRequest?
    @State private var initialMusicMode = false
    @State private var activeStreamOptions: [String: OrbirayAppState.StandaloneLaunchPayload] = [:]
    @State private var showPlaylistSheet = false
    @State private var generation = UUID()
    @State private var hasPrevious = false
    @State private var hasNext = false

    private func open(_ url: URL) {
        openURLs([url])
    }

    private func openURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if urls.count == 1, let deepLink = OrbirayDeepLink.parse(urls[0]) {
            if deepLink.newWindow && request != nil {
                appState.registerPendingStandaloneLaunch(
                    OrbirayAppState.StandaloneLaunchPayload(
                        url: deepLink.targetURL,
                        title: deepLink.title ?? deepLink.targetURL.lastPathComponent,
                        startPosition: deepLink.startSeconds,
                        musicMode: deepLink.musicMode
                    )
                )
                openWindow(id: "external-video", value: deepLink.targetURL)
                return
            }
            initialMusicMode = deepLink.musicMode
            let item = PlaylistQueueItem(url: deepLink.targetURL, title: deepLink.title)
            queue.replace(with: [item], selecting: 0)
            loadQueueItem(item, startPosition: deepLink.startSeconds)
            return
        }
        if urls.count == 1, let payload = appState.consumePendingStandaloneLaunch(for: urls[0]) {
            initialMusicMode = payload.musicMode
            let item = PlaylistQueueItem(url: payload.url, title: payload.title)
            activeStreamOptions[item.id] = payload
            queue.replace(with: [item], selecting: 0)
            loadQueueItem(item, startPosition: payload.startPosition)
            return
        }
        var items: [PlaylistQueueItem] = []
        for url in urls {
            if url.isFileURL && ["m3u", "m3u8"].contains(url.pathExtension.lowercased()),
               let content = try? String(contentsOf: url, encoding: .utf8) {
                items.append(contentsOf: M3UPlaylistCodec.parse(content, relativeTo: url.deletingLastPathComponent()))
            } else if url.isFileURL || NetworkStreamResolver.validatedURL(from: url.absoluteString) != nil {
                items.append(PlaylistQueueItem(url: url))
            }
        }
        guard !items.isEmpty else { return }
        initialMusicMode = false
        queue.replace(with: items, selecting: 0)
        loadQueueItem(items[0], startPosition: 0)
    }

    private func loadQueueItem(_ item: PlaylistQueueItem, startPosition: Double = 0) {
        guard let url = item.url else { return }
        if let payload = activeStreamOptions[item.id] {
            request = appState.makeDirectStreamLaunchRequest(
                url: url,
                title: payload.title,
                headers: payload.headers,
                hintsExtension: payload.hintsExtension,
                startPosition: startPosition > 0 ? startPosition : payload.startPosition,
                subtitleURLs: payload.subtitleURLs
            )
        } else {
            request = PlaybackLaunchRequest(url: url, title: item.title, startPosition: startPosition)
        }
        hasPrevious = queue.items.indices.contains(queue.currentIndex - 1)
        hasNext = queue.items.indices.contains(queue.currentIndex + 1)
        generation = UUID()
    }

    private func moveQueue(delta: Int) {
        if queue.items.count > 1 {
            let next = queue.currentIndex + delta
            guard queue.items.indices.contains(next) else { return }
            queue.currentIndex = next
            loadQueueItem(queue.items[next])
        } else if let url = request?.url, url.isFileURL {
            let current = generation
            Task {
                if let nextURL = await adjacentVideo(url, delta: delta),
                   generation == current, self.request != nil {
                    open(nextURL)
                }
            }
        }
    }

    var body: some View {
        ZStack {
            Color.black
            if let request {
                let standaloneQueue = PlayerQueue(
                    title: request.title,
                    labels: queue.items.map(\.title),
                    selected: queue.currentIndex,
                    autoPlayNext: queue.items.count > 1,
                    select: { chosen in
                        guard queue.items.indices.contains(chosen) else { return }
                        queue.currentIndex = chosen
                        loadQueueItem(queue.items[chosen])
                    }
                )
                PlayerWindowView(
                    launchRequest: request,
                    preferNativeDolbyMode: preferNative,
                    initialMusicMode: initialMusicMode,
                    resolveHeaders: { sid in appState.playbackHeaders(for: sid) },
                    resolveExternalSubtitles: { sid in await appState.playbackExternalSubtitles(for: sid) },
                    resolveCachedOnlineSubtitles: resolveCachedOnlineSubtitles,
                    onReleaseSession: { sid in await appState.releasePlaybackSession(id: sid) },
                    onSearchOnlineSubtitles: onSearchOnlineSubtitles,
                    onDownloadOnlineSubtitle: onDownloadOnlineSubtitle,
                    onDismiss: { dismiss() }
                )
                    .environmentObject(sizing)
                    .environment(\.playerQueue, standaloneQueue)
                    .environment(\.playbackActions, PlaybackActions(
                        standalone: true,
                        retry: {
                            if let cur = queue.currentItem {
                                loadQueueItem(cur)
                            } else {
                                open(request.url)
                            }
                        },
                        open: open,
                        move: moveQueue,
                        hasPrevious: queue.items.count > 1 ? queue.items.indices.contains(queue.currentIndex - 1) : hasPrevious,
                        hasNext: queue.items.count > 1 ? queue.items.indices.contains(queue.currentIndex + 1) : hasNext,
                        autoPlayNext: queue.items.count > 1 && queue.items.indices.contains(queue.currentIndex + 1),
                        nextTitle: queue.items.indices.contains(queue.currentIndex + 1) ? queue.items[queue.currentIndex + 1].title : nil,
                        openPlaylist: { showPlaylistSheet = true },
                        advanceForLoopMode: { mode in
                            guard queue.items.count > 1, let nextIdx = queue.nextIndex(for: mode) else { return false }
                            queue.currentIndex = nextIdx
                            loadQueueItem(queue.items[nextIdx])
                            return true
                        }
                    ))
                    .id(generation)
            } else {
                Text(uiText("拖入视频、音频或 .m3u8 播放列表", "Drop video, audio, or .m3u8 playlist")).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .dropDestination(for: URL.self) { urls, _ in
                        guard !urls.isEmpty else { return false }
                        openURLs(urls)
                        return true
                    }
            }
        }
        .sheet(isPresented: $showPlaylistSheet, onDismiss: {
            hasPrevious = queue.items.indices.contains(queue.currentIndex - 1)
            hasNext = queue.items.indices.contains(queue.currentIndex + 1)
            if queue.items.isEmpty {
                request = nil
            } else if let cur = queue.currentItem, cur.url != request?.url {
                loadQueueItem(cur)
            }
        }) {
            EditablePlaylistSheet(
                queue: queue,
                onSelectIndex: { idx in
                    guard queue.items.indices.contains(idx) else { return }
                    queue.currentIndex = idx
                    loadQueueItem(queue.items[idx])
                },
                onClose: { showPlaylistSheet = false }
            )
        }
        .onAppear {
            if request == nil, let initialURL {
                open(initialURL)
            }
        }
        .task(id: generation) {
            guard queue.items.count <= 1, let url = request?.url, url.isFileURL else {
                return
            }
            async let prev = adjacentVideo(url, delta: -1)
            async let next = adjacentVideo(url, delta: 1)
            let (p, n) = await (prev, next)
            guard !Task.isCancelled, request?.url == url else { return }
            hasPrevious = p != nil
            hasNext = n != nil
        }
        .ignoresSafeArea()
        .frame(minWidth: 480, minHeight: 270)
        .navigationTitle(request?.title ?? uiText("视频播放"))
        .environment(\.locale, Locale(identifier: language))
        .preferredColorScheme(.dark)
        .tint(theme.accent)
        .focusedSceneValue(\.externalOpen, open)
        .onOpenURL(perform: open)
        .onChange(of: request?.playbackSessionId) { previous, _ in
            if let previous {
                Task { await appState.releasePlaybackSession(id: previous) }
            }
        }
        .onDisappear {
            if let sid = request?.playbackSessionId {
                Task { await appState.releasePlaybackSession(id: sid) }
            }
            request = nil
            sizing.reset()
        }
    }
}

/// Own the playback subtree inside a representable. SwiftUI manages the window root.
private struct PlaybackHost<Content: View>: NSViewRepresentable {
    let active: Bool
    let sizing: PlaybackWindowSizing
    let onClose: () -> Void
    @ViewBuilder let content: () -> Content

    final class Anchor: NSView {
        var host: NSHostingView<Content>?
        var current: PlaybackHost?
        @objc private func windowClosing() {
            current?.sizing.reset()
            current?.onClose()
            host?.removeFromSuperview()
            host = nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            if let window {
                NotificationCenter.default.addObserver(self, selector: #selector(windowClosing), name: NSWindow.willCloseNotification, object: window)
            }
            if window == nil {
                host?.removeFromSuperview()
                host = nil
            } else { update() }
        }

        func update() {
            guard let current, let window else { return }
            if current.active {
                if let host {
                    host.rootView = current.content()
                    return
                }
                current.sizing.begin(in: window)
                let overlay = NSHostingView(rootView: current.content())
                overlay.wantsLayer = true
                overlay.safeAreaRegions = []
                overlay.sizingOptions = []
                overlay.frame = bounds
                overlay.autoresizingMask = [.width, .height]
                host = overlay
                current.sizing.libraryOverlay = overlay
                addSubview(overlay)
            } else if let old = host {
                current.sizing.libraryOverlay = nil
                host = nil

                // 提前以平滑淡入恢复标题栏工具条（保持 toolbar.isVisible 始终不变，内层零位移）。
                if !current.sizing.willToggleFullScreenOnRestore {
                    current.sizing.restoreChrome(animated: true)
                }

                NSAnimationContext.runAnimationGroup { context in
                    context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.30
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    old.animator().setFrameOrigin(NSPoint(x: -old.frame.width, y: 0))
                } completionHandler: { [weak self] in
                    Task { @MainActor in
                        old.removeFromSuperview()
                        if let self, self.host == nil { current.sizing.restore() }
                    }
                }
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Anchor, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    func makeNSView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.wantsLayer = true
        return anchor
    }
    func updateNSView(_ view: Anchor, context: Context) {
        view.current = self
        view.update()
    }
}

private struct PendingPlayback: Identifiable {
    let id = UUID()
    var title: String = ""
    let error: @MainActor () -> String?
    let load: @MainActor () async -> PlaybackLaunchRequest?
}

/// Prepare the source during the slide, but mount the decoder only once settled.
private struct SlidingPlayback<Content: View>: View {
    let pending: PendingPlayback?
    let cancel: () -> Void
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var presented = false
    @State private var settled = false

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black
                if settled {
                    if pending != nil {
                        ProgressView().controlSize(.small).colorScheme(.dark)
                        Button(uiText("取消加载"), systemImage: "xmark", action: cancel)
                            .keyboardShortcut(.cancelAction)
                            .padding(.top, 44).padding(.leading, 16)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else {
                        content()
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .offset(x: presented ? 0 : geometry.size.width)
            .onAppear {
                guard !presented else { return }
                if reduceMotion {
                    presented = true
                    settled = true
                    return
                }
                withAnimation(.easeInOut(duration: 0.30), completionCriteria: .removed) {
                    presented = true
                } completion: {
                    settled = true
                }
            }
        }
        .clipped()
    }
}
#endif

#if !os(macOS)
private struct MobilePlayerHost<Player: View>: View {
    let sessionID: UUID
    let title: String
    let sourceKey: String?
    let files: [VFSEntry]
    let initial: Int
    let autoPlayNext: Bool
    var initialMusicMode: Bool = false
    var isMinimizedToPiP: Bool = false
    let prepare: @MainActor (VFSEntry?) async -> PlaybackLaunchRequest?
    @State private var selection: Int?
    @State private var episodes: [VideoEpisodeMetadata] = []
    @State private var matchedSeasons: [Int: Int] = [:]
    @State private var isMusicModeActive: Bool = false
    private var index: Int { selection ?? initial }
    private var queue: PlayerQueue {
        let multiple = Set(episodes.map(\.season)).count > 1
        let labels = files.map { file -> String in
            guard let number = VideoFilenameMetadataParser.extractSeasonEpisode(from: file) else {
                return (file.name as NSString).deletingPathExtension
            }
            let selected = matchedSeasons[number.season] ?? number.season
            let name = episodes.first { $0.season == selected && $0.episode == number.episode }?.title ?? ""
            let season = multiple || selected != 1 ? uiText("第 \(selected) 季 · ", "Season \(selected) · ") : ""
            return season + uiText("第 \(number.episode) 集", "Episode \(number.episode)") + (name.isEmpty ? "" : " - " + name)
        }
        return PlayerQueue(title: title, labels: labels, selected: index, autoPlayNext: autoPlayNext) { next in
            guard files.indices.contains(next), next != index else { return }
            selection = next
            // 保留已挂载的 PlayerWindowView，避免在画中画中切集或锁屏切集时卸载播放器销毁 PiP / 遗留幽灵音轨。
            attempt += 1
        }
    }
    let state: OrbirayAppState
    let close: () -> Void
    let player: (PlaybackLaunchRequest, ((Bool) -> Void)?) -> Player
    @State private var request: PlaybackLaunchRequest?
    @State private var failure: String?
    @State private var attempt = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let request {
                player(request) { musicActive in
                    isMusicModeActive = musicActive
                }
                .environment(\.playerQueue, queue)
                .environment(\.playerSessionID, sessionID)
                .environment(\.isPlayerMinimizedToPiP, isMinimizedToPiP)
                .task(id: index) {
                    guard files.indices.contains(index), VideoFilenameMetadataParser.extractSeasonEpisode(from: files[index]) != nil else { return }
                    let info = await state.galleryMetadata(files[index], sourceKey: sourceKey)
                    if !Task.isCancelled, let local = VideoFilenameMetadataParser.extractSeasonEpisode(from: files[index]) {
                        matchedSeasons[local.season] = info?.matchedSeason
                        episodes = info?.episodes ?? []
                    }
                }
            } else {
                VStack(spacing: 20) {
                    if let failure {
                        Text(failure)
                        Button(uiText("重试")) { attempt += 1 }
                    } else {
                        ProgressView(uiText("正在打开影片…"))
                    }
                    Button(uiText("返回"), action: close)
                }.padding()
            }
        }
        .onAppear {
            isMusicModeActive = initialMusicMode
        }
        #if os(iOS)
        .background {
            Group {
                if !isMinimizedToPiP && !isMusicModeActive {
                    PlaybackOrientation()
                }
            }
            .transaction { $0.animation = nil }
        }
        #endif
        .preferredColorScheme(.dark)
        .onChange(of: request?.playbackSessionId) { previous, _ in
            if let previous {
                Task { await state.releasePlaybackSession(id: previous) }
            }
        }
        .onDisappear {
            if let sid = request?.playbackSessionId {
                request = nil
                Task { await state.releasePlaybackSession(id: sid) }
            }
        }
        .task(id: attempt) {
            failure = nil
            guard !Task.isCancelled else { return }
            let result = await prepare(files.indices.contains(index) ? files[index] : nil)
            guard !Task.isCancelled else {
                if let id = result?.playbackSessionId { await state.releasePlaybackSession(id: id) }
                return
            }
            if let result {
                request = result
            } else {
                request = nil
                failure = state.lastPlaybackErrorMessage ?? uiText("无法打开影片，请检查文件来源。")
                if isMinimizedToPiP {
                    NotificationCenter.default.post(name: .orbirayPiPRestoreUserInterface, object: sessionID)
                }
            }
        }
    }
}
#endif
