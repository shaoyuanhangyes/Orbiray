import Darwin
import CorePlayer
import SharedUI
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#endif
import VFSKit
import PlatformHUD

public enum SidebarDestination: String, CaseIterable, Identifiable {
    case home = "主屏幕"
    case files = "文件"
    case settings = "设置"
    case search = "搜索"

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

@main
public struct OrbirayApp: App {
    @StateObject private var appState = OrbirayAppState()
    @State private var selectedSection: SidebarDestination? = .home
    @ObservedObject private var theme = OrbirayTheme.shared
    @State private var searchText = ""
    @State private var searchSort = 0
    @State private var searchSelection: GallerySelection?
    @State private var selectedGallery: GallerySelection?
    @State private var didInitializeHome = false
    #if !os(macOS)
    @State private var homePath = NavigationPath()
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
    private func startPlayback(_ file: VFSEntry, files: [VFSEntry], title: String = "",
                               sourceKey: String? = nil,
                               autoPlayNext: Bool = false,
                               prepare: @escaping @MainActor (VFSEntry) async -> PlaybackLaunchRequest?) {
        guard mobileLaunch == nil else { return }
        let list = files.contains(where: { $0.id == file.id }) ? files : [file]
        mobileLaunch = MobileLaunch(title: title, sourceKey: sourceKey, files: list, selected: list.firstIndex { $0.id == file.id } ?? 0, autoPlayNext: autoPlayNext) {
            await prepare($0 ?? file)
        }
    }

    private func startGallery(_ title: GalleryTitle, file: VFSEntry) {
        let files = galleryPlaybackQueue(for: title, startingWith: file)
        startPlayback(file, files: files, title: title.title, sourceKey: title.sourceKey, autoPlayNext: title.isSeries || files.count > 1) {
            await appState.prepareGalleryPlayback($0, sourceKey: title.sourceKey)
        }
    }
    #else
    @State private var activeFullscreenRequest: PlaybackLaunchRequest?
    #endif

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

    private func playList<T: Identifiable>(_ entries: [T], selected: T,
        label: (T) -> String = { _ in "" },
        autoPlayNext: Bool = false,
        error: @escaping @MainActor () -> String? = { nil },
        load: @escaping @MainActor (T) async -> PlaybackLaunchRequest?) {
        let position = entries.firstIndex { $0.id == selected.id }
        let list = position == nil ? [selected] : entries
        playlistAutoPlayNext = autoPlayNext
        playlist = list.map { entry in PendingPlayback(title: label(entry), error: error) { await load(entry) } }
        selectVideo(position ?? 0)
    }

    private func moveVideo(_ delta: Int) {
        let next = index + delta
        if playlist.count == 1, let file = activeFullscreenRequest?.url, file.isFileURL {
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
    }

    private func openFile(_ url: URL) {
        let request = PlaybackLaunchRequest(url: url)
        playList([request], selected: request) { $0 }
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
            .modifier(LibraryFullScreenToolbar())
            .overlay {
                PlaybackHost(active: showingPlayer, sizing: playbackSize, onClose: finishPlayback) {
                    SlidingPlayback(pending: pending, cancel: finishPlayback) {
                        if let failure {
                            PlaybackFailure(message: failure, standalone: false,
                                retry: { selectVideo(index) }, close: finishPlayback)
                        } else if let request = activeFullscreenRequest {
                            playbackView(request)
                                .environmentObject(playbackSize)
                                .environment(\.playbackActions, PlaybackActions(
                                    retry: { selectVideo(index) }, open: openFile,
                                    move: moveVideo,
                                    hasPrevious: playlist.indices.contains(index - 1),
                                    hasNext: playlist.indices.contains(index + 1),
                                    autoPlayNext: playlistAutoPlayNext && playlist.indices.contains(index + 1),
                                    nextTitle: playlist.indices.contains(index + 1) ? (playlist[index + 1].title.isEmpty ? uiText("下一集", "Next Episode") : playlist[index + 1].title) : nil))
                                .id(request.id)
                        }
                    }
                }
                .ignoresSafeArea()
                .allowsHitTesting(showingPlayer)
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
            .environment(\.locale, Locale(identifier: language))
            .id(language)
            .task(id: [metadataLanguage, artworkLanguage]) {
                guard appState.hasCompletedInitialSourceLoad else { return }
                await appState.refreshMediaLanguages()
            }
            .onChange(of: language) { _, _ in Task { await appState.refreshGallery(); await appState.refreshMetadataCacheSummary() } }
        }
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(after: .newItem) {
                Button(uiText("打开本地视频…")) {
                    openLocalVideoInLightMode()
                }
                .keyboardShortcut("o", modifiers: .command)

                Button(uiText("添加本地文件夹来源…")) {
                    selectedSection = .files
                    pickAndAddLocalFolderSource()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            }
        }

        Window(uiText("视频播放"), id: "external-video") {
            ExternalVideo(preferNative: appState.preferNativeDolbyMode)
        }
        .handlesExternalEvents(matching: ["*"])
        .defaultSize(width: 960, height: 540)
        .windowStyle(.hiddenTitleBar)

        #else
        WindowGroup {
            TabView(selection: $selectedSection) {
                NavigationStack(path: $homePath) { posterWallView }
                    .tabItem { Label(uiText("主屏幕"), systemImage: "play") }.tag(Optional(SidebarDestination.home))
                NavigationStack { filesView }
                    .tabItem { Label(uiText("文件"), systemImage: "folder") }.tag(Optional(SidebarDestination.files))
                NavigationStack { settingsView }
                    .tabItem { Label(uiText("设置"), systemImage: "gearshape") }.tag(Optional(SidebarDestination.settings))
                searchView
                    .tabItem { Label(uiText("搜索"), systemImage: "magnifyingglass") }.tag(Optional(SidebarDestination.search))
            }
            #if os(iOS)
            .modifier(AdaptiveSidebarTabStyle())
            #endif
            .environment(\.locale, Locale(identifier: language))
            .id(language)
            .task(id: [metadataLanguage, artworkLanguage]) {
                guard appState.hasCompletedInitialSourceLoad else { return }
                await appState.refreshMediaLanguages()
            }
            .onChange(of: language) { _, _ in Task { await appState.refreshGallery(); await appState.refreshMetadataCacheSummary() } }
            .preferredColorScheme(.dark)
            .tint(theme.accent)
            .onChange(of: appState.activeGallerySourceKeys) { previous, keys in
                if let item = selectedGallery, !keys.contains(item.title.sourceKey) { selectedGallery = nil }
                if let item = searchSelection, !keys.contains(item.title.sourceKey) { searchSelection = nil }
                #if !os(macOS)
                let removedSource = previous.contains { !keys.contains($0) }
                if removedSource && !homePath.isEmpty {
                    homePath = NavigationPath()
                }
                #endif
            }
            .fullScreenCover(item: $mobileLaunch) { launch in
                MobilePlayerHost(title: launch.title, sourceKey: launch.sourceKey, files: launch.files, initial: launch.selected, autoPlayNext: launch.autoPlayNext, prepare: launch.prepare, state: appState, close: { mobileLaunch = nil },
                                 player: playbackView)
            }
            .onOpenURL { url in
                mobileLaunch = MobileLaunch(title: "", sourceKey: nil, files: [], selected: 0, autoPlayNext: false) { _ in PlaybackLaunchRequest(url: url) }
            }
        }
        #endif
    }

    private func playbackView(_ req: PlaybackLaunchRequest) -> some View {
        PlayerWindowView(
            launchRequest: req,
            preferNativeDolbyMode: appState.preferNativeDolbyMode,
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
                mobileLaunch = nil
                #endif
            }
        )
    }

    @ViewBuilder
    private var detailContent: some View {
        switch selectedSection ?? .home {
        case .home:
            NavigationStack {
                DetailSlide(visible: selectedGallery != nil) {
                    posterWallView
                } detail: {
                    if let gallery = selectedGallery {
                        galleryDetail(gallery)
                    }
                }
                #if os(macOS)
                .onExitCommand {
                    selectedGallery = nil
                }
                #endif
            }
        case .files:
            NavigationStack { filesView }
        case .search:
            searchView
        case .settings:
            settingsView
        }
    }

    private var filesView: some View {
        filesContent
            .environment(\.scanningArtwork, !appState.scanningNetworkSourceIDs.isEmpty)
            .environment(\.directoryCacheVersion, appState.directoryCacheVersion)
    }

    @ViewBuilder private var filesContent: some View {
        if appState.browsingFolder != nil {
            fileBrowserView.toolbar {
                ToolbarItem(placement: .navigation) {
                    Button(uiText("文件"), systemImage: "chevron.left") { appState.closeFolder() }
                }
            }
        } else {
            mediaSourcesView
        }
    }

    private var searchView: some View {
        SearchTabContainerView(
            titles: appState.galleryTitles,
            searchText: $searchText,
            searchSort: $searchSort,
            selection: $searchSelection,
            watching: appState.cardWatching,
            unwatchedCounts: appState.seasonUnwatchedCounts,
            bookmarkedIDs: appState.bookmarkedTitleIDs,
            favoritedIDs: appState.favoritedTitleIDs,
            detailBuilder: { galleryDetail($0, search: true) }
        )
    }

    private var posterWallView: some View {
        Group {
        #if os(iOS)
        PhoneHome(items: appState.galleryTitles, watching: appState.watching,
                  watchingSeasons: appState.watchingSeasons, seasonWatching: appState.cardWatching,
                  unwatchedCounts: appState.unwatchedCounts, seasonUnwatchedCounts: appState.seasonUnwatchedCounts,
                  bookmarkedIDs: appState.bookmarkedTitleIDs, favoritedIDs: appState.favoritedTitleIDs,
                  isObscured: !homePath.isEmpty,
                  isBootstrapping: appState.isBootstrappingLibrary,
                  scanning: !appState.scanningNetworkSourceIDs.isEmpty, error: appState.libraryErrorMessage,
                  open: { homePath.append($0) }, play: { selection in
            guard let entry = appState.preferredFile(selection.title, inSeason: selection.season) else { return }
            startGallery(selection.title, file: entry)
        }, files: { selectedSection = .files }, refresh: { appState.rescanAll() })
        #else
        PosterWallView(
            isLoading: !appState.scanningNetworkSourceIDs.isEmpty,
            isBootstrapping: appState.isBootstrappingLibrary,
            isObscured: {
                #if os(macOS)
                selectedGallery != nil
                #else
                !homePath.isEmpty
                #endif
            }(),
            watching: appState.watching,
            watchingSeasons: appState.watchingSeasons,
            seasonWatching: appState.cardWatching,
            unwatchedCounts: appState.unwatchedCounts,
            seasonUnwatchedCounts: appState.seasonUnwatchedCounts,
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
                let title = selection.title
                guard let entry = appState.preferredFile(title, inSeason: selection.season) else { return }
                #if os(macOS)
                let queue = galleryPlaybackQueue(for: title, startingWith: entry)
                playList(queue, selected: entry,
                         label: { $0.name },
                         autoPlayNext: title.isSeries || queue.count > 1,
                         error: { appState.remoteBrowserErrorMessage }) {
                    await appState.prepareGalleryPlayback($0, sourceKey: title.sourceKey)
                }
                #else
                startGallery(title, file: entry)
                #endif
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

    private func galleryDetail(_ selection: GallerySelection, search: Bool = false) -> some View {
        let item = selection.title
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
            play: { entry in
                #if os(macOS)
                let queue = galleryPlaybackQueue(for: item, startingWith: entry)
                playList(queue, selected: entry,
                         label: { $0.name },
                         autoPlayNext: item.isSeries || queue.count > 1,
                         error: { appState.remoteBrowserErrorMessage }) {
                    await appState.prepareGalleryPlayback($0, sourceKey: item.sourceKey)
                }
                #else
                startGallery(item, file: entry)
                #endif
                return true
            },
            load: { await appState.galleryMetadata($0, sourceKey: item.sourceKey) },
            still: {
                await appState.loadEpisodeStillData(for: $0, season: $1, episode: $2, stillURLString: $3, showIdentity: $4)
            },
            isEntryWatched: { entry in
                appState.isEpisodeWatched(sourceKey: item.sourceKey, entry: entry)
            },
            onToggleWatched: { entry, watched in
                appState.setEpisodeWatched(watched, sourceKey: item.sourceKey, entry: entry)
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
            } : nil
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
                let videos = appState.remoteBrowserEntries.filter(\.isPlayableVideo)
                let sameSeries = videos.filter { $0.id == entry.id || NextEpisodeResolver.isSameSeriesEpisode(entry, $0) }
                let allowAutoNext = sameSeries.count > 1
                let queueList = allowAutoNext ? sameSeries : videos
                #if os(macOS)
                playList(queueList, selected: entry,
                         label: { $0.name },
                         autoPlayNext: allowAutoNext,
                         error: { appState.remoteBrowserErrorMessage }) {
                    await appState.prepareRemotePlaybackRequest(for: $0)
                }
                #else
                startPlayback(entry, files: queueList, sourceKey: appState.activeNetworkSource.map(GalleryTitle.key), autoPlayNext: allowAutoNext) { await appState.prepareRemotePlaybackRequest(for: $0) }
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
            } : nil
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
            isLoading: appState.isLoadingBrowser,
            errorMessage: appState.browserErrorMessage,
            onOpenDirectory: appState.openBrowserDirectory,
            onNavigateUp: appState.navigateBrowserUp,
            onPlayFile: { entry in
                guard let source = appState.browsingFolder else { return }
                let key = GalleryTitle.key(source)
                let videos = appState.browserEntries.filter(\.isPlayableVideo)
                let sameSeries = videos.filter { $0.id == entry.id || NextEpisodeResolver.isSameSeriesEpisode(entry, $0) }
                let allowAutoNext = sameSeries.count > 1
                let queueList = allowAutoNext ? sameSeries : videos
                #if os(macOS)
                playList(queueList, selected: entry, label: { $0.name }, autoPlayNext: allowAutoNext) {
                    await appState.prepareGalleryPlayback($0, sourceKey: key)
                }
                #else
                startPlayback(entry, files: queueList, sourceKey: key, autoPlayNext: allowAutoNext) { await appState.prepareGalleryPlayback($0, sourceKey: key) }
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
                playList([item], selected: item, label: { $0.title }) {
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
            }
        )
        .onAppear {
            appState.refreshSavedTMDBKeyStatus()
            appState.refreshSavedOpenSubtitlesKeyStatus()
            Task { await appState.refreshOfflineDownloads() }
        }
    }

    #if os(macOS)
    private func openLocalVideoInLightMode() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = uiText("选择视频文件、蓝光 ISO、BDMV 目录或 MPLS 播放列表")
        panel.allowedContentTypes = [.movie, .audiovisualContent, .folder] +
            ["iso", "bdmv", "mpls", "dnxhd", "dnxhr", "avs2", "vc1", "vvc", "266", "h266", "mkv", "m2ts"].compactMap { UTType(filenameExtension: $0) }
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

/// 隔离搜索页状态与检索缓存：仅在搜索词、排序或片库变化时计算结果，避免在「主屏幕」「文件」「设置」页触发任何无效搜索重算。
private struct SearchTabContainerView<Detail: View>: View {
    let titles: [GalleryTitle]
    @Binding var searchText: String
    @Binding var searchSort: Int
    @Binding var selection: GallerySelection?
    let watching: [String: Double]
    let unwatchedCounts: [String: Int]
    let bookmarkedIDs: Set<String>
    let favoritedIDs: Set<String>
    let detailBuilder: (GallerySelection) -> Detail

    @State private var cachedResults: [GalleryDisplayItem] = []
    @State private var hasComputedInitial = false

    private func recomputeResults() {
        cachedResults = GalleryDisplayItem.search(in: titles, query: searchText, sort: searchSort)
        hasComputedInitial = true
    }

    var body: some View {
        NavigationStack {
            LibraryResults(
                items: cachedResults,
                watching: watching,
                unwatchedCounts: unwatchedCounts,
                bookmarkedIDs: bookmarkedIDs,
                favoritedIDs: favoritedIDs,
                isObscured: selection != nil,
                open: { selection = $0 }
            )
            .navigationTitle(uiText("搜索"))
            .searchable(text: $searchText, prompt: uiText("片名、文件名或类型"))
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Picker(uiText("排序"), selection: $searchSort) {
                            Text(uiText("默认")).tag(0)
                            Text(uiText("年份（新到旧）")).tag(1)
                            Text(uiText("年份（旧到新）")).tag(2)
                        }
                    } label: {
                        Label(uiText("排序"), systemImage: "arrow.up.arrow.down")
                    }
                }
            }
            .navigationDestination(item: $selection) { detailBuilder($0) }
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
    }
}

#if os(macOS)
private struct LibraryFullScreenToolbar: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.windowToolbarFullScreenVisibility(.visible)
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
    let preferNative: Bool
    @Environment(\.dismissWindow) private var dismissWindow
    @StateObject private var sizing = PlaybackWindowSizing()
    @State private var request: PlaybackLaunchRequest?
    @State private var generation = UUID()

    private func open(_ url: URL) {
        guard url.isFileURL else { return }
        request = PlaybackLaunchRequest(url: url)
        generation = UUID()
    }

    var body: some View {
        ZStack {
            Color.black
            if let request {
                PlayerWindowView(launchRequest: request, preferNativeDolbyMode: preferNative,
                    onDismiss: { dismissWindow(id: "external-video") })
                    .environmentObject(sizing)
                    .environment(\.playbackActions, PlaybackActions(standalone: true,
                        retry: { open(request.url) }, open: open, move: { delta in
                            let current = generation
                            Task {
                                if let url = await adjacentVideo(request.url, delta: delta),
                                   generation == current, self.request != nil { open(url) }
                            }
                        }))
                    .id(generation)
            } else {
                Text(uiText("拖入视频或从访达打开")).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .dropDestination(for: URL.self) { urls, _ in
                        guard let url = urls.first else { return false }
                        open(url)
                        return true
                    }
            }
        }
        .ignoresSafeArea()
        .frame(minWidth: 480, minHeight: 270)
        .navigationTitle(request?.title ?? uiText("视频播放"))
        .focusedSceneValue(\.externalOpen, open)
        .onOpenURL(perform: open)
        .onDisappear { request = nil; sizing.reset() }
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
    let title: String
    let sourceKey: String?
    let files: [VFSEntry]
    let initial: Int
    let autoPlayNext: Bool
    let prepare: @MainActor (VFSEntry?) async -> PlaybackLaunchRequest?
    @State private var selection: Int?
    @State private var episodes: [VideoEpisodeMetadata] = []
    @State private var matchedSeasons: [Int: Int] = [:]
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
            request = nil
            attempt += 1
        }
    }
    let state: OrbirayAppState
    let close: () -> Void
    let player: (PlaybackLaunchRequest) -> Player
    @State private var request: PlaybackLaunchRequest?
    @State private var failure: String?
    @State private var attempt = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let request {
                player(request).id(request.id)
                    .environment(\.playerQueue, queue)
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
        #if os(iOS)
        .background(PlaybackOrientation())
        #endif
        .preferredColorScheme(.dark)
        .task(id: attempt) {
            failure = nil
            guard !Task.isCancelled else { return }
            let result = await prepare(files.indices.contains(index) ? files[index] : nil)
            guard !Task.isCancelled else {
                if let id = result?.playbackSessionId { await state.releasePlaybackSession(id: id) }
                return
            }
            if let result { request = result }
            else { failure = state.remoteBrowserErrorMessage ?? uiText("无法打开影片，请检查文件来源。") }
        }
    }
}
#endif
