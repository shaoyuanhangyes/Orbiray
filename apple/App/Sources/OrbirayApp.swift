import CorePlayer
import SharedUI
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#endif

public enum SidebarDestination: String, CaseIterable, Identifiable {
    case home = "海报墙"
    case sources = "媒体源"
    case files = "文件直连"
    case settings = "设置"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .home: return "film.stack"
        case .sources: return "externaldrive.connected.to.line.below"
        case .files: return "folder"
        case .settings: return "gearshape"
        }
    }
}

@main
public struct OrbirayApp: App {
    @StateObject private var appState = OrbirayAppState()
    @State private var selectedSection: SidebarDestination? = .home
    @State private var selectedItem: LibraryItemViewModel?
    @State private var activeFullscreenRequest: PlaybackLaunchRequest?

    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    #endif

    public init() {}

    public var body: some Scene {
        #if os(macOS)
        // macOS 库模式主窗口（NavigationSplitView 毛玻璃侧边栏）
        WindowGroup("Orbiray", id: "library") {
            NavigationSplitView {
                List(SidebarDestination.allCases, selection: $selectedSection) { section in
                    Label(section.rawValue, systemImage: section.systemImage)
                        .tag(section)
                }
                .navigationSplitViewColumnWidth(min: 180, ideal: 210)
            } detail: {
                detailContent
            }
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    OrbirayMarkView(size: 18)
                }
                ToolbarItem(placement: .automatic) {
                    if let user = appState.currentUsername {
                        Button {
                            selectedSection = .settings
                        } label: {
                            Label(user, systemImage: appState.isRealtimeSyncConnected ? "person.crop.circle.badge.checkmark" : "person.crop.circle")
                        }
                    } else {
                        Button {
                            selectedSection = .settings
                        } label: {
                            Label("未登录（离线）", systemImage: "person.crop.circle")
                        }
                    }
                }
            }
            .onOpenURL { url in
                // 双击本地文件直接进入轻模式悬浮播放窗，不阻塞于登录或建库
                openWindow(id: "lightweight-player", value: PlaybackLaunchRequest(url: url))
            }
            .onChange(of: appState.currentUserId) { _, _ in
                // 退出登录或切换账号时立即清理详情导航栈，防止跨账号残留
                selectedItem = nil
                activeFullscreenRequest = nil
            }
            .onChange(of: appState.pendingSwitchToSourcesSidebar) { _, shouldSwitch in
                if shouldSwitch {
                    selectedSection = .sources
                    appState.pendingSwitchToSourcesSidebar = false
                }
            }
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("打开本地视频…") {
                    openLocalVideoInLightMode()
                }
                .keyboardShortcut("o", modifiers: .command)

                Button("添加本地文件夹媒体源…") {
                    pickAndAddLocalFolderSource()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(!appState.isSignedIn)
            }
        }

        // macOS 轻模式 / 续播悬浮窗（支持离线直放与带 file_id 的续播/进度保存）
        // 双重禁止系统窗口恢复：
        // 1) BorderlessWindowBridge 设置 NSWindow.isRestorable = false，阻止 AppKit 写入恢复状态；
        // 2) 若系统仍从旧缓存还原出前次进程的 PlaybackLaunchRequest（!request.isFromCurrentProcess）或空请求，
        //    绝不打开旧文件，首帧自动静默关闭该旧播放窗。
        WindowGroup("播放", id: "lightweight-player", for: PlaybackLaunchRequest.self) { $request in
            Group {
                if let validRequest = request, validRequest.isFromCurrentProcess {
                    PlayerWindowView(
                        launchRequest: validRequest,
                        preferNativeDolbyMode: appState.preferNativeDolbyMode,
                        onSaveProgress: { itemId, pos, dur, audio, sub in
                            Task {
                                await appState.savePlaybackProgress(
                                    itemId: itemId,
                                    positionSec: pos,
                                    durationSec: dur,
                                    selectedAudioTrack: audio,
                                    selectedSubTrack: sub
                                )
                            }
                        },
                        resolveHeaders: { sessionId in
                            appState.playbackHeaders(for: sessionId)
                        },
                        onReleaseSession: { sessionId in
                            await appState.releasePlaybackSession(id: sessionId)
                        }
                    )
                    .frame(minWidth: 720, minHeight: 405)
                } else {
                    Color.clear
                        .frame(width: 1, height: 1)
                        .onAppear {
                            dismissWindow(id: "lightweight-player")
                        }
                }
            }
            .onChange(of: appState.currentUserId) { _, _ in
                // 退出或切换账号时自动关闭绑定了账号媒体库条目的旧播放窗
                if request?.itemId != nil {
                    dismissWindow(id: "lightweight-player")
                }
            }
        }
        .windowStyle(.hiddenTitleBar)
        #else
        // iOS / iPadOS / tvOS：默认海报墙 TabView + 媒体源 + 文件直连 + 设置
        WindowGroup {
            TabView {
                NavigationStack {
                    posterWallView
                        .navigationTitle("Orbiray")
                        .navigationDestination(item: $selectedItem) { item in
                            detailView(for: item)
                        }
                }
                .tabItem {
                    Label("海报墙", systemImage: "film.stack")
                }

                NavigationStack {
                    mediaSourcesView
                }
                .tabItem {
                    Label("媒体源", systemImage: "externaldrive")
                }

                NavigationStack {
                    fileBrowserView
                }
                .tabItem {
                    Label("文件", systemImage: "folder")
                }

                NavigationStack {
                    settingsView
                }
                .tabItem {
                    Label("设置", systemImage: "gearshape")
                }
            }
            .fullScreenCover(item: $activeFullscreenRequest) { req in
                PlayerWindowView(
                    launchRequest: req,
                    preferNativeDolbyMode: appState.preferNativeDolbyMode,
                    onSaveProgress: { itemId, pos, dur, audio, sub in
                        Task {
                            await appState.savePlaybackProgress(
                                itemId: itemId,
                                positionSec: pos,
                                durationSec: dur,
                                selectedAudioTrack: audio,
                                selectedSubTrack: sub
                            )
                        }
                    },
                    resolveHeaders: { sessionId in
                        appState.playbackHeaders(for: sessionId)
                    },
                    onReleaseSession: { sessionId in
                        await appState.releasePlaybackSession(id: sessionId)
                    },
                    onDismiss: { activeFullscreenRequest = nil }
                )
            }
            .onOpenURL { url in
                activeFullscreenRequest = PlaybackLaunchRequest(url: url)
            }
            .onChange(of: appState.currentUserId) { _, _ in
                selectedItem = nil
                activeFullscreenRequest = nil
            }
        }
        #endif
    }

    @ViewBuilder
    private var detailContent: some View {
        switch selectedSection ?? .home {
        case .home:
            NavigationStack {
                posterWallView
                    .navigationDestination(item: $selectedItem) { item in
                        detailView(for: item)
                    }
            }
        case .sources:
            mediaSourcesView
        case .files:
            fileBrowserView
        case .settings:
            settingsView
        }
    }

    private var posterWallView: some View {
        PosterWallView(
            continueWatching: appState.continueWatching,
            recentlyAdded: appState.recentlyAdded,
            movies: appState.movies,
            tvShows: appState.tvShows,
            isSignedIn: appState.isSignedIn,
            isLoading: appState.isLibraryLoading,
            statusBanner: appState.libraryStatusBanner,
            errorMessage: appState.libraryErrorMessage,
            onSelectItem: { item in
                selectedItem = item
            },
            onOpenLocalFile: {
                #if os(macOS)
                openLocalVideoInLightMode()
                #endif
            },
            onAddFolderSource: {
                #if os(macOS)
                pickAndAddLocalFolderSource()
                #endif
            },
            onRefresh: {
                Task { await appState.refreshLibraryHome() }
            },
            onGoToSettings: {
                selectedSection = .settings
            }
        )
    }

    private func detailView(for item: LibraryItemViewModel) -> some View {
        MediaDetailView(
            item: item,
            refreshTrigger: appState.libraryRefreshRevision,
            onLoadDetail: { itemId in
                await appState.loadLibraryDetail(itemId: itemId)
            },
            onPlay: { chosen in
                Task {
                    if let req = await appState.preparePlaybackRequest(for: chosen) {
                        #if os(macOS)
                        openWindow(id: "lightweight-player", value: req)
                        #else
                        activeFullscreenRequest = req
                        #endif
                    }
                }
            },
            onRebindSource: { sourceId in
                #if os(macOS)
                pickAndRebindLocalFolder(sourceId: sourceId)
                #endif
            }
        )
    }

    private var mediaSourcesView: some View {
        MediaSourcesView(
            isSignedIn: appState.isSignedIn,
            sources: appState.sourceRows,
            networkSources: appState.networkSources,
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
            onAddLocalFolder: {
                #if os(macOS)
                pickAndAddLocalFolderSource()
                #endif
            },
            onScanSource: { sourceId in
                Task { await appState.scanSource(sourceId: sourceId) }
            },
            onRebindSource: { sourceId in
                #if os(macOS)
                pickAndRebindLocalFolder(sourceId: sourceId)
                #endif
            },
            onDeleteSource: { sourceId in
                Task { await appState.deleteSource(sourceId: sourceId) }
            },
            onRefreshSources: {
                Task {
                    await appState.reloadNetworkSources()
                    await appState.refreshSources()
                }
            },
            onGoToSettings: {
                selectedSection = .settings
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
            onOpenRemoteDirectory: { entry in
                Task { await appState.openRemoteSubdirectory(entry) }
            },
            onPlayRemoteEntry: { entry in
                Task {
                    if let req = await appState.prepareRemotePlaybackRequest(for: entry) {
                        #if os(macOS)
                        openWindow(id: "lightweight-player", value: req)
                        #else
                        activeFullscreenRequest = req
                        #endif
                    }
                }
            },
            onNavigateRemoteUp: {
                Task { await appState.navigateRemoteUp() }
            },
            onSelectRemoteBreadcrumb: { idx in
                Task { await appState.navigateRemoteBreadcrumb(index: idx) }
            },
            onRefreshRemoteDirectory: {
                Task { await appState.refreshRemoteDirectory() }
            },
            onCloseRemoteBrowser: {
                Task { await appState.closeRemoteBrowser() }
            }
        )
        .task {
            await appState.reloadNetworkSources()
            if appState.isSignedIn {
                await appState.refreshSources()
            }
        }
    }

    private var fileBrowserView: some View {
        FileBrowserView(
            entries: appState.browserEntries,
            currentPath: appState.currentBrowserPath,
            isLoading: appState.isLoadingBrowser,
            errorMessage: appState.browserErrorMessage,
            onOpenDirectory: appState.openBrowserDirectory,
            onNavigateUp: appState.navigateBrowserUp,
            onPlayFile: { entry in
                guard let fileURL = try? appState.resolveBrowserEntryURL(entry) else { return }
                let req = PlaybackLaunchRequest(url: fileURL)
                #if os(macOS)
                openWindow(id: "lightweight-player", value: req)
                #else
                activeFullscreenRequest = req
                #endif
            },
            onPickLocalFolder: {
                #if os(macOS)
                if let folderURL = pickLocalFolderPanel(prompt: "选择浏览目录") {
                    appState.setLocalRoot(folderURL)
                }
                #endif
            }
        )
        .task { await appState.reloadBrowser() }
    }

    private var settingsView: some View {
        SettingsView(
            serverBaseURL: $appState.serverBaseURLString,
            preferNativeDolbyMode: $appState.preferNativeDolbyMode,
            signedInUsername: appState.currentUsername,
            isAuthBusy: appState.isAuthBusy,
            authErrorMessage: appState.authErrorMessage,
            authStatusMessage: appState.authStatusMessage,
            isRealtimeSyncConnected: appState.isRealtimeSyncConnected,
            mpvAvailable: appState.libraryPlayerController.mpvBackend.isAvailable,
            pendingOfflineEventsCount: appState.pendingOfflineEventsCount,
            conflicts: appState.progressConflicts,
            onLogin: { u, p in
                Task { await appState.login(username: u, password: p) }
            },
            onRegister: { u, p in
                Task { await appState.register(username: u, password: p) }
            },
            onLogout: {
                Task { await appState.logout() }
            },
            onSyncNow: {
                Task { await appState.syncOfflineQueueNow() }
            },
            onResolveConflictUseServer: { eventId in
                Task { await appState.resolveConflictUseServer(eventId: eventId) }
            },
            onResolveConflictForceLocal: { conflict in
                Task { await appState.resolveConflictForceLocal(conflict) }
            },
            onResetServerURL: {
                appState.resetServerBaseURLToDefault()
            }
        )
    }

    #if os(macOS)
    private func openLocalVideoInLightMode() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.movie, .audiovisualContent]
        if panel.runModal() == .OK, let url = panel.url {
            openWindow(id: "lightweight-player", value: PlaybackLaunchRequest(url: url))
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
        guard let folderURL = pickLocalFolderPanel(prompt: "添加媒体源") else { return }
        Task { await appState.addLocalFolderSource(folderURL: folderURL) }
    }

    private func pickAndRebindLocalFolder(sourceId: String) {
        guard let folderURL = pickLocalFolderPanel(prompt: "重新映射目录") else { return }
        Task { await appState.rebindLocalFolder(sourceId: sourceId, folderURL: folderURL) }
    }
    #endif
}
