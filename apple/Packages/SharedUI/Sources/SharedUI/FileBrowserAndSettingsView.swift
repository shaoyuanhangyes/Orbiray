import CorePlayer
import NetworkClient
import SwiftUI
import VFSKit

public struct FileBrowserView: View {
    public let title: String
    public let entries: [VFSEntry]
    public let currentPath: String
    public let isLoading: Bool
    public let errorMessage: String?
    public let onOpenDirectory: (VFSEntry) -> Void
    public let onNavigateUp: () -> Void
    public let onPlayFile: (VFSEntry) -> Void
    public let onPickLocalFolder: (() -> Void)?
    public let onLoadEntryMetadata: ((VFSEntry, [VFSEntry]) async -> VideoEntryDetailMetadata?)?
    public let onLoadSiblingPoster: ((VFSEntry) async -> Data?)?
    public let onLoadCardInfo: ((VFSEntry) async -> FolderPosterCardInfo)?
    public let onLoadEpisodeStill: ((VFSEntry, Int, Int, String?, String?) async -> Data?)?
    public let onSearchMetadataCandidates: ((String, String) async -> MetadataSearchReport)?
    public let onApplyMetadataCandidate: ((MetadataSearchCandidate, VFSEntry) async -> VideoEntryDetailMetadata?)?
    public let onInvalidateMetadata: ((VFSEntry) async -> Void)?
    public let isEntryWatched: ((VFSEntry) -> Bool)?
    public let onToggleWatched: ((VFSEntry, Bool) -> Void)?
    public let isEntryBookmarked: ((VFSEntry) -> Bool)?
    public let onToggleBookmarked: ((VFSEntry, Bool) -> Void)?
    public let isEntryFavorited: ((VFSEntry) -> Bool)?
    public let onToggleFavorited: ((VFSEntry, Bool) -> Void)?

    @State private var selectedEntry: VFSEntry?
    @State private var selectedMergedVersions: [VFSEntry]?
    @State private var isAutoEnteredDetail: Bool = false
    @AppStorage("files.listMode") private var listMode = false
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @Environment(\.scanningArtwork) private var scanningArtwork
    @State private var entryCardInfos: [String: FolderPosterCardInfo] = [:]
    @State private var editingMetadataEntry: VFSEntry?

    public init(
        title: String = uiText("文件直连"),
        entries: [VFSEntry],
        currentPath: String,
        isLoading: Bool = false,
        errorMessage: String? = nil,
        onOpenDirectory: @escaping (VFSEntry) -> Void,
        onNavigateUp: @escaping () -> Void,
        onPlayFile: @escaping (VFSEntry) -> Void,
        onPickLocalFolder: (() -> Void)? = nil,
        onLoadEntryMetadata: ((VFSEntry, [VFSEntry]) async -> VideoEntryDetailMetadata?)? = nil,
        onLoadSiblingPoster: ((VFSEntry) async -> Data?)? = nil,
        onLoadCardInfo: ((VFSEntry) async -> FolderPosterCardInfo)? = nil,
        onLoadEpisodeStill: ((VFSEntry, Int, Int, String?, String?) async -> Data?)? = nil,
        onSearchMetadataCandidates: ((String, String) async -> MetadataSearchReport)? = nil,
        onApplyMetadataCandidate: ((MetadataSearchCandidate, VFSEntry) async -> VideoEntryDetailMetadata?)? = nil,
        onInvalidateMetadata: ((VFSEntry) async -> Void)? = nil,
        isEntryWatched: ((VFSEntry) -> Bool)? = nil,
        onToggleWatched: ((VFSEntry, Bool) -> Void)? = nil,
        isEntryBookmarked: ((VFSEntry) -> Bool)? = nil,
        onToggleBookmarked: ((VFSEntry, Bool) -> Void)? = nil,
        isEntryFavorited: ((VFSEntry) -> Bool)? = nil,
        onToggleFavorited: ((VFSEntry, Bool) -> Void)? = nil
    ) {
        self.title = title
        self.entries = entries
        self.currentPath = currentPath
        self.isLoading = isLoading
        self.errorMessage = errorMessage
        self.onOpenDirectory = onOpenDirectory
        self.onNavigateUp = onNavigateUp
        self.onPlayFile = onPlayFile
        self.onPickLocalFolder = onPickLocalFolder
        self.onLoadEntryMetadata = onLoadEntryMetadata
        self.onLoadSiblingPoster = onLoadSiblingPoster
        self.onLoadCardInfo = onLoadCardInfo
        self.onLoadEpisodeStill = onLoadEpisodeStill
        self.onSearchMetadataCandidates = onSearchMetadataCandidates
        self.onApplyMetadataCandidate = onApplyMetadataCandidate
        self.onInvalidateMetadata = onInvalidateMetadata
        self.isEntryWatched = isEntryWatched
        self.onToggleWatched = onToggleWatched
        self.isEntryBookmarked = isEntryBookmarked
        self.onToggleBookmarked = onToggleBookmarked
        self.isEntryFavorited = isEntryFavorited
        self.onToggleFavorited = onToggleFavorited
    }

    public var body: some View {
        DetailSlide(visible: selectedEntry != nil) {
            directoryListView
        } detail: {
            if let entry = selectedEntry {
                let folderName = currentPath.split(separator: "/").last.map(String.init) ?? title
                let merged = selectedMergedVersions
                let isMergedMovie = (merged?.count ?? 0) > 1
                VideoEntryDetailView(
                    entry: entry,
                    siblingEntries: isMergedMovie ? (merged ?? entries) : entries,
                    sourceLabel: uiText("本机"),
                    folderTitle: folderName,
                    onBack: {
                        let shouldPopDir = isAutoEnteredDetail
                        if shouldPopDir && !currentPath.isEmpty {
                            onNavigateUp()
                        }
                        selectedEntry = nil
                        selectedMergedVersions = nil
                        isAutoEnteredDetail = false
                    },
                    onPlay: { chosen in
                        onPlayFile(chosen)
                    },
                    onLoadMetadata: onLoadEntryMetadata,
                    onLoadSiblingPoster: onLoadSiblingPoster,
                    onLoadEpisodeStill: onLoadEpisodeStill,
                    onSearchMetadataCandidates: onSearchMetadataCandidates,
                    onApplyMetadataCandidate: onApplyMetadataCandidate,
                    onInvalidateMetadata: onInvalidateMetadata,
                    isEntryWatched: isEntryWatched,
                    onToggleWatched: onToggleWatched,
                    initialBookmarked: isEntryBookmarked?(entry) ?? false,
                    onToggleBookmarked: onToggleBookmarked.map { handler in { value in handler(entry, value) } },
                    initialFavorited: isEntryFavorited?(entry) ?? false,
                    onToggleFavorited: onToggleFavorited.map { handler in { value in handler(entry, value) } },
                    isSameTitleCollection: isMergedMovie,
                    forcedMediaType: isMergedMovie ? "movie" : nil
                )
            }
        }
        .sheet(item: $editingMetadataEntry) { targetEntry in
            MetadataMatchEditorSheet(
                entry: targetEntry,
                onSearch: { keyword, filter in
                    await onSearchMetadataCandidates?(keyword, filter) ?? MetadataSearchReport(items: [], message: uiText("搜索不可用"))
                },
                onSelectCandidate: { candidate in
                    let updated = await onApplyMetadataCandidate?(candidate, targetEntry)
                    if let updated {
                        entryCardInfos[targetEntry.relativePath] = FolderPosterCardInfo(
                            posterData: updated.posterData ?? updated.backdropData,
                            year: updated.year,
                            displayTitle: updated.displayTitle, originalTitle: updated.originalTitle
                        )
                    }
                    guard updated != nil else { return false }
                    editingMetadataEntry = nil
                    return true
                },
                onCancel: {
                    editingMetadataEntry = nil
                }
            )
        }
        .onChange(of: currentPath) { _, _ in
            selectedEntry = nil
            selectedMergedVersions = nil
            isAutoEnteredDetail = false
        }
        .onChange(of: entries) { _, newEntries in
            autoEnterDetailIfSingleItemFolder(newEntries)
        }
        // The directory listing can arrive before poster indexing finishes.
        .onChange(of: isLoading) { _, loading in
            if !loading { autoEnterDetailIfSingleItemFolder(entries) }
        }
        .onAppear {
            autoEnterDetailIfSingleItemFolder(entries)
        }
    }

    private func autoEnterDetailIfSingleItemFolder(_ list: [VFSEntry]) {
        guard !isLoading, selectedEntry == nil, !currentPath.isEmpty else { return }
        if let primaryVideo = FolderPosterGridHelper.autoDetailPrimaryVideo(in: list) {
            isAutoEnteredDetail = true
            selectedEntry = primaryVideo
        }
    }

    @State private var positions = DirectoryPositions()
    private var viewportKey: DirectoryPositions.Key {
        .init(path: currentPath, list: listMode)
    }

    private func openFolder(_ entry: VFSEntry) {
        positions.leave(viewportKey, item: entry.id, entries: listMode ? entries : displayEntries)
        onOpenDirectory(entry)
    }

    private var displayEntries: [VFSEntry] {
        entries.filter { $0.isDirectory || $0.isPlayableVideo }
    }

    private var directoryListView: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
            }

            if isLoading && displayEntries.isEmpty {
                ProgressView(uiText("加载目录中…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if displayEntries.isEmpty {
                ContentUnavailableView(
                    uiText("空目录"),
                    systemImage: "folder",
                    description: Text(uiText("选择本地文件夹或配置媒体源后即可浏览海报与播放。"))
                )
            } else if !listMode {
                let gridItems = FolderPosterGridHelper.groupedPosterGridItems(entries: displayEntries, cardInfos: entryCardInfos)
                let isExpanded: Bool = {
                    #if os(iOS)
                    return horizontalSizeClass == .regular
                    #else
                    return false
                    #endif
                }()
                ScrollView {
                    LazyVGrid(
                        columns: [FileStyle.column(isExpanded: isExpanded)],
                        alignment: .leading,
                        spacing: isExpanded ? 24 : 20
                    ) {
                        ForEach(gridItems) { item in
                            let entry = item.primaryEntry
                            FolderPosterCard(
                                entry: entry,
                                cardInfo: item.cardInfo,
                                versionCount: item.mergedVideos.count
                            )
                            .fileAction {
                                if item.isMergedMultiVersion, let primaryVideo = item.mergedVideos.first {
                                    isAutoEnteredDetail = false
                                    selectedMergedVersions = item.mergedVideos
                                    selectedEntry = primaryVideo
                                } else if entry.isDirectory {
                                    openFolder(entry)
                                } else if entry.isPlayableVideo {
                                    isAutoEnteredDetail = false
                                    selectedMergedVersions = nil
                                    selectedEntry = entry
                                }
                            }
                            .contextMenu {
                                let isCollection = entryCardInfos[entry.relativePath]?.isCollectionFolder == true
                                if !isCollection, onSearchMetadataCandidates != nil && onApplyMetadataCandidate != nil {
                                    Button {
                                        editingMetadataEntry = entry
                                    } label: {
                                        Label(uiText("修改元数据 / 重新匹配…"), systemImage: "magnifyingglass")
                                    }
                                }
                                if !isCollection, let onInvalidateMetadata {
                                    Button {
                                        Task {
                                            for target in item.memberEntries {
                                                await onInvalidateMetadata(target)
                                                entryCardInfos.removeValue(forKey: target.relativePath)
                                                if let infoLoader = onLoadCardInfo {
                                                    entryCardInfos[target.relativePath] = await infoLoader(target)
                                                } else if let loader = onLoadSiblingPoster,
                                                          let data = await loader(target) {
                                                    entryCardInfos[target.relativePath] = FolderPosterCardInfo(posterData: data)
                                                }
                                            }
                                        }
                                    } label: {
                                        Label(uiText("清除缓存并重新刮削"), systemImage: "arrow.clockwise")
                                    }
                                }
                            }
                            .task(id: "\(entry.relativePath)#\(scanningArtwork ? "scan" : "ready")#\(selectedEntry == nil ? "grid" : "detail")") {
                                guard selectedEntry == nil, entryCardInfos[entry.relativePath]?.posterData == nil else { return }
                                if let infoLoader = onLoadCardInfo {
                                    let info = await infoLoader(entry)
                                    guard !Task.isCancelled, selectedEntry == nil else { return }
                                    entryCardInfos[entry.relativePath] = info
                                } else if let loader = onLoadSiblingPoster,
                                          let data = await loader(entry) {
                                    guard !Task.isCancelled, selectedEntry == nil else { return }
                                    entryCardInfos[entry.relativePath] = FolderPosterCardInfo(posterData: data)
                                }
                            }
                        }
                    }
                    .scrollTargetLayout()
                    .padding(isExpanded ? 24 : 16)
                }
                .modifier(DirectoryViewport(positions: positions, key: viewportKey, entries: gridItems.map(\.primaryEntry)))
            } else {
                List(entries) { entry in
                    Button {
                        if entry.isDirectory {
                            openFolder(entry)
                        } else if entry.isPlayableVideo {
                            isAutoEnteredDetail = false
                            selectedEntry = entry
                        }
                    } label: {
                        HStack(spacing: 12) {
                            FileStyle.cover(entry.isDirectory ? "folder" : (entry.isPlayableVideo ? "film" : "doc"), compact: true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name)
                                    .lineLimit(1)
                                if !entry.isDirectory {
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if entry.isDirectory || entry.isPlayableVideo {
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.black)
                }
                .listStyle(.plain)
                #if !os(tvOS)
                .scrollContentBackground(.hidden)
                #endif
                .modifier(DirectoryViewport(positions: positions, key: viewportKey, entries: entries))
            }
        }
        .modifier(DirectoryStyle(title: currentPath.split(separator: "/").last.map(String.init) ?? title,
                                 back: currentPath.isEmpty ? nil : onNavigateUp, pick: onPickLocalFolder))
    }
}

public struct SettingsView: View {
    @ObservedObject private var theme = OrbirayTheme.shared
    @State private var showLanguages = false
    @AppStorage(AppLanguage.key) private var language = "zh-Hans"
    @Binding public var preferNativeDolbyMode: Bool
    public let mpvAvailable: Bool
    public let hasSavedTMDBAPIKey: Bool
    public let metadataCacheSummary: String
    public let onSaveTMDBAPIKey: (String) -> Void
    public let onClearTMDBAPIKey: () -> Void
    public let onClearMetadataCache: () -> Void
    public let metadataBackfillStatus: String
    public let onRetryTMDBAuthorization: (() -> Void)?
    public let hasSavedOpenSubtitlesKey: Bool
    public let onSaveOpenSubtitlesKey: (String) -> Void
    public let onClearOpenSubtitlesKey: () -> Void
    public let offlineDownloads: [OfflineDownloadItem]
    public let offlineStorageSummary: String
    public let onPauseOfflineDownload: (String) -> Void
    public let onResumeOfflineDownload: (OfflineDownloadItem) -> Void
    public let onDeleteOfflineDownload: (String) -> Void
    public let onPlayOfflineDownload: (OfflineDownloadItem) -> Void
    @Binding public var iCloudSyncEnabled: Bool
    public let iCloudAvailability: ICloudAvailability
    @Binding public var mediaServerSyncEnabled: Bool
    public let syncStatusMessage: String
    public let onSyncNow: (() -> Void)?

    @State private var tmdbAPIKeyInput: String = ""
    @State private var openSubtitlesKeyInput: String = ""

    public init(
        preferNativeDolbyMode: Binding<Bool>,
        mpvAvailable: Bool,
        hasSavedTMDBAPIKey: Bool = false,
        metadataCacheSummary: String = uiText("尚未缓存影片元数据"),
        onSaveTMDBAPIKey: @escaping (String) -> Void = { _ in },
        onClearTMDBAPIKey: @escaping () -> Void = {},
        onClearMetadataCache: @escaping () -> Void = {},
        metadataBackfillStatus: String = "",
        onRetryTMDBAuthorization: (() -> Void)? = nil,
        hasSavedOpenSubtitlesKey: Bool = false,
        onSaveOpenSubtitlesKey: @escaping (String) -> Void = { _ in },
        onClearOpenSubtitlesKey: @escaping () -> Void = {},
        offlineDownloads: [OfflineDownloadItem] = [],
        offlineStorageSummary: String = "",
        onPauseOfflineDownload: @escaping (String) -> Void = { _ in },
        onResumeOfflineDownload: @escaping (OfflineDownloadItem) -> Void = { _ in },
        onDeleteOfflineDownload: @escaping (String) -> Void = { _ in },
        onPlayOfflineDownload: @escaping (OfflineDownloadItem) -> Void = { _ in },
        iCloudSyncEnabled: Binding<Bool> = .constant(false),
        iCloudAvailability: ICloudAvailability = .available,
        mediaServerSyncEnabled: Binding<Bool> = .constant(false),
        syncStatusMessage: String = "",
        onSyncNow: (() -> Void)? = nil
    ) {
        self._preferNativeDolbyMode = preferNativeDolbyMode
        self.mpvAvailable = mpvAvailable
        self.hasSavedTMDBAPIKey = hasSavedTMDBAPIKey
        self.metadataCacheSummary = metadataCacheSummary
        self.onSaveTMDBAPIKey = onSaveTMDBAPIKey
        self.onClearTMDBAPIKey = onClearTMDBAPIKey
        self.onClearMetadataCache = onClearMetadataCache
        self.metadataBackfillStatus = metadataBackfillStatus
        self.onRetryTMDBAuthorization = onRetryTMDBAuthorization
        self.hasSavedOpenSubtitlesKey = hasSavedOpenSubtitlesKey
        self.onSaveOpenSubtitlesKey = onSaveOpenSubtitlesKey
        self.onClearOpenSubtitlesKey = onClearOpenSubtitlesKey
        self.offlineDownloads = offlineDownloads
        self.offlineStorageSummary = offlineStorageSummary
        self.onPauseOfflineDownload = onPauseOfflineDownload
        self.onResumeOfflineDownload = onResumeOfflineDownload
        self.onDeleteOfflineDownload = onDeleteOfflineDownload
        self.onPlayOfflineDownload = onPlayOfflineDownload
        self._iCloudSyncEnabled = iCloudSyncEnabled
        self.iCloudAvailability = iCloudAvailability
        self._mediaServerSyncEnabled = mediaServerSyncEnabled
        self.syncStatusMessage = syncStatusMessage
        self.onSyncNow = onSyncNow
    }

    public var body: some View {
        Form {
            Section {
                Button { showLanguages = true } label: {
                    HStack {
                        Label(uiText("语言", "Language"), systemImage: "globe")
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }
                .sheet(isPresented: $showLanguages) { MediaLanguageSettings() }

                Picker(uiText("界面语言", "Interface language"), selection: $language) {
                    Text("简体中文").tag("zh-Hans")
                    Text("English").tag("en")
                }

                NavigationLink {
                    ThemeColorSettingsView(theme: theme)
                } label: {
                    HStack {
                        Label(uiText("主题颜色", "Accent Color"), systemImage: "paintpalette")
                        Spacer()
                        Circle()
                            .fill(theme.accent)
                            .frame(width: 14, height: 14)
                        Text(theme.hexString)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                NavigationLink {
                    TMDBMetadataSettingsView(
                        hasSavedTMDBAPIKey: hasSavedTMDBAPIKey,
                        metadataCacheSummary: metadataCacheSummary,
                        tmdbAPIKeyInput: $tmdbAPIKeyInput,
                        onSaveTMDBAPIKey: onSaveTMDBAPIKey,
                        onClearTMDBAPIKey: onClearTMDBAPIKey,
                        onClearMetadataCache: onClearMetadataCache,
                        metadataBackfillStatus: metadataBackfillStatus,
                        onRetryTMDBAuthorization: onRetryTMDBAuthorization
                    )
                } label: {
                    HStack {
                        Label(uiText("TMDB 与元数据缓存", "TMDB & Metadata Cache"), systemImage: "sparkles.tv")
                        Spacer()
                        Text(hasSavedTMDBAPIKey ? uiText("已配置", "Configured") : uiText("未配置", "Not Set"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                NavigationLink {
                    PlaybackEngineSettingsView(
                        preferNativeDolbyMode: $preferNativeDolbyMode,
                        mpvAvailable: mpvAvailable
                    )
                } label: {
                    HStack {
                        Label(uiText("播放内核", "Playback Engine"), systemImage: "play.circle")
                        Spacer()
                        Text(mpvAvailable ? "libmpv" : "AVFoundation")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                NavigationLink {
                    OnlineSubtitleSettingsView(
                        hasSavedKey: hasSavedOpenSubtitlesKey,
                        keyInput: $openSubtitlesKeyInput,
                        onSave: onSaveOpenSubtitlesKey,
                        onClear: onClearOpenSubtitlesKey
                    )
                } label: {
                    HStack {
                        Label(uiText("在线字幕", "Online Subtitles"), systemImage: "captions.bubble")
                        Spacer()
                        Text(hasSavedOpenSubtitlesKey ? uiText("已配置", "Configured") : uiText("未配置", "Not Set"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                #if !os(tvOS)
                NavigationLink {
                    OfflineDownloadsSettingsView(
                        items: offlineDownloads,
                        storageSummary: offlineStorageSummary,
                        onPause: onPauseOfflineDownload,
                        onResume: onResumeOfflineDownload,
                        onDelete: onDeleteOfflineDownload,
                        onPlay: onPlayOfflineDownload
                    )
                } label: {
                    HStack {
                        Label(uiText("离线下载", "Offline Downloads"), systemImage: "arrow.down.circle")
                        Spacer()
                        Text(offlineDownloads.isEmpty ? uiText("暂无任务", "Empty") : "\(offlineDownloads.count)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                #endif

                NavigationLink {
                    SyncSettingsView(
                        iCloudSyncEnabled: $iCloudSyncEnabled,
                        iCloudAvailability: iCloudAvailability,
                        mediaServerSyncEnabled: $mediaServerSyncEnabled,
                        statusMessage: syncStatusMessage,
                        onSyncNow: onSyncNow
                    )
                } label: {
                    HStack {
                        Label(uiText("同步（可选）", "Sync (Optional)"), systemImage: "arrow.triangle.2.circlepath")
                        Spacer()
                        Text((iCloudSyncEnabled || mediaServerSyncEnabled) ? uiText("已开启", "On") : uiText("关闭", "Off"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(uiText("设置"))
    }
}

private struct ThemeColorSettingsView: View {
    @ObservedObject var theme: OrbirayTheme

    var body: some View {
        Form {
            Section {
                #if !os(tvOS)
                ColorPicker(
                    uiText("自定义 RGB 颜色盘", "Custom Color"),
                    selection: Binding(
                        get: { theme.accent },
                        set: { theme.setColor($0) }
                    ),
                    supportsOpacity: false
                )
                #endif
                HStack(spacing: 10) {
                    Text(uiText("当前色值", "Hex")).foregroundStyle(.secondary)
                    Text(theme.hexString).monospaced()
                    Spacer()
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(theme.accent)
                        .frame(width: 28, height: 18)
                }
            }
            #if os(tvOS)
            Section("RGB") {
                tvOSChannelRow("R", value: $theme.red)
                tvOSChannelRow("G", value: $theme.green)
                tvOSChannelRow("B", value: $theme.blue)
            }
            #else
            Section("RGB") {
                HStack { Text("R").frame(width: 16); Slider(value: $theme.red, in: 0...1); Text("\(Int((theme.red * 255).rounded()))").monospacedDigit().frame(width: 34, alignment: .trailing) }
                HStack { Text("G").frame(width: 16); Slider(value: $theme.green, in: 0...1); Text("\(Int((theme.green * 255).rounded()))").monospacedDigit().frame(width: 34, alignment: .trailing) }
                HStack { Text("B").frame(width: 16); Slider(value: $theme.blue, in: 0...1); Text("\(Int((theme.blue * 255).rounded()))").monospacedDigit().frame(width: 34, alignment: .trailing) }
            }
            #endif
            Section(uiText("预设", "Presets")) {
                HStack(spacing: 14) {
                    ForEach([
                        ("Gemini", 0.259, 0.522, 0.957),
                        ("Infuse", 1.0, 0.584, 0.0),
                        ("Purple", 0.686, 0.322, 0.871),
                        ("Green", 0.204, 0.780, 0.349),
                        ("Coral", 1.0, 0.271, 0.227)
                    ], id: \.0) { preset in
                        Button {
                            theme.setRGB(r: preset.1, g: preset.2, b: preset.3)
                        } label: {
                            Circle()
                                .fill(Color(red: preset.1, green: preset.2, blue: preset.3))
                                .frame(width: 26, height: 26)
                                .overlay(Circle().stroke(.white.opacity(0.6), lineWidth: 1.5))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(preset.0)
                    }
                    Spacer()
                    Button(uiText("恢复默认", "Reset")) {
                        theme.reset()
                    }
                    .font(.caption)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(uiText("主题颜色", "Accent Color"))
    }

    #if os(tvOS)
    private func tvOSChannelRow(_ label: String, value: Binding<Double>) -> some View {
        HStack {
            Text(label).frame(width: 24)
            Spacer()
            Button("-") { value.wrappedValue = max(0, value.wrappedValue - 13.0 / 255.0) }
            Text("\(Int((value.wrappedValue * 255).rounded()))")
                .monospacedDigit()
                .frame(width: 56, alignment: .center)
            Button("+") { value.wrappedValue = min(1, value.wrappedValue + 13.0 / 255.0) }
        }
    }
    #endif
}

private struct TMDBMetadataSettingsView: View {
    let hasSavedTMDBAPIKey: Bool
    let metadataCacheSummary: String
    @Binding var tmdbAPIKeyInput: String
    let onSaveTMDBAPIKey: (String) -> Void
    let onClearTMDBAPIKey: () -> Void
    let onClearMetadataCache: () -> Void
    var metadataBackfillStatus: String = ""
    var onRetryTMDBAuthorization: (() -> Void)? = nil

    var body: some View {
        Form {
            Section(uiText("TMDB API Key")) {
                SecureField(
                    hasSavedTMDBAPIKey ? uiText("已保存在 Keychain（输入新 Key 可覆盖）") : uiText("输入 TMDB API Key 或 Read Access Token"),
                    text: $tmdbAPIKeyInput
                )
                .adaptiveTextFieldStyle()

                HStack(spacing: 12) {
                    Button(uiText("保存 TMDB Key")) {
                        let key = tmdbAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !key.isEmpty {
                            onSaveTMDBAPIKey(key)
                            tmdbAPIKeyInput = ""
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(tmdbAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if hasSavedTMDBAPIKey {
                        Button(uiText("清除 Key"), role: .destructive, action: onClearTMDBAPIKey)
                            .buttonStyle(.bordered)
                    }
                }
            }
            Section(uiText("本地缓存", "Local Cache")) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(metadataCacheSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(uiText("清空缓存"), action: onClearMetadataCache)
                            .buttonStyle(.bordered)
                    }
                    if !metadataBackfillStatus.isEmpty || onRetryTMDBAuthorization != nil {
                        HStack(spacing: 12) {
                            if !metadataBackfillStatus.isEmpty {
                                Text(metadataBackfillStatus)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            if let onRetryTMDBAuthorization {
                                Button(uiText("授权重试并补齐语言", "Authorize & Retry Backfill"), action: onRetryTMDBAuthorization)
                                    .buttonStyle(.bordered)
                            }
                        }
                    }
                }
                Text(uiText("刮削的海报、背景图、评分与演员表均持久化保存在本机用户数据目录，二次打开零网络秒加载。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(uiText("TMDB 与元数据缓存", "TMDB & Metadata Cache"))
    }
}

private struct PlaybackEngineSettingsView: View {
    @Binding var preferNativeDolbyMode: Bool
    let mpvAvailable: Bool

    var body: some View {
        Form {
            Section {
                HStack {
                    Text(uiText("LGPL 动态 libmpv"))
                    Spacer()
                    Text(mpvAvailable ? uiText("已加载（动态框架）") : uiText("未检测到动态框架（自动使用 AVFoundation）"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle(uiText("原生杜比模式（MP4/MOV 优先 AVPlayer）"), isOn: $preferNativeDolbyMode)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(uiText("播放内核", "Playback Engine"))
    }
}

private struct OnlineSubtitleSettingsView: View {
    let hasSavedKey: Bool
    @Binding var keyInput: String
    let onSave: (String) -> Void
    let onClear: () -> Void

    var body: some View {
        Form {
            Section(uiText("OpenSubtitles API Key", "OpenSubtitles API Key")) {
                SecureField(
                    hasSavedKey ? uiText("已保存在 Keychain（输入新 Key 可覆盖）") : uiText("输入 OpenSubtitles API Key"),
                    text: $keyInput
                )
                .adaptiveTextFieldStyle()

                HStack(spacing: 12) {
                    Button(uiText("保存 Key", "Save Key")) {
                        let trimmed = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        onSave(trimmed)
                        keyInput = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if hasSavedKey {
                        Button(uiText("清除 Key", "Clear Key"), role: .destructive, action: onClear)
                            .buttonStyle(.bordered)
                    }
                }

                Text(uiText("密钥仅保存在本机系统钥匙串，不硬编码、不上传、不打印日志。播放时可在字幕菜单中在线搜索并下载字幕。", "Your key is stored locally in Keychain only. Never hardcoded or logged."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(uiText("在线字幕", "Online Subtitles"))
    }
}

#if !os(tvOS)
private struct OfflineDownloadsSettingsView: View {
    let items: [OfflineDownloadItem]
    let storageSummary: String
    let onPause: (String) -> Void
    let onResume: (OfflineDownloadItem) -> Void
    let onDelete: (String) -> Void
    let onPlay: (OfflineDownloadItem) -> Void

    var body: some View {
        Form {
            if !storageSummary.isEmpty {
                Section(uiText("本地存储", "Local Storage")) {
                    Text(storageSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section(uiText("下载队列与已离线影片", "Download Queue & Offline Media")) {
                if items.isEmpty {
                    Text(uiText("暂无离线下载任务。可在 NAS / WebDAV 影片详情页点击离线按钮加入队列。", "No offline downloads yet. Start one from a NAS / WebDAV video detail page."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(item.title)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                Spacer()
                                Text(statusText(for: item))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if item.state == .downloading || item.state == .paused || item.state == .queued {
                                ProgressView(value: item.progress)
                            }
                            if let err = item.errorMessage, item.state == .failed {
                                Text(err)
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                            HStack(spacing: 10) {
                                if item.state == .completed {
                                    Button(uiText("离线播放", "Play Offline")) { onPlay(item) }
                                        .buttonStyle(.borderedProminent)
                                } else if item.state == .downloading || item.state == .queued {
                                    Button(uiText("暂停", "Pause")) { onPause(item.id) }
                                        .buttonStyle(.bordered)
                                } else {
                                    Button(uiText("继续", "Resume")) { onResume(item) }
                                        .buttonStyle(.borderedProminent)
                                }
                                Spacer()
                                Button(uiText("删除", "Delete"), role: .destructive) { onDelete(item.id) }
                                    .buttonStyle(.bordered)
                            }
                            .font(.caption)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(uiText("离线下载", "Offline Downloads"))
    }

    private func statusText(for item: OfflineDownloadItem) -> String {
        switch item.state {
        case .queued: return uiText("排队中", "Queued")
        case .downloading: return "\(Int((item.progress * 100).rounded()))%"
        case .paused: return uiText("已暂停 \(Int((item.progress * 100).rounded()))%", "Paused \(Int((item.progress * 100).rounded()))%")
        case .completed: return uiText("已完成", "Completed")
        case .failed: return uiText("失败", "Failed")
        }
    }
}
#endif

private struct SyncSettingsView: View {
    @Binding var iCloudSyncEnabled: Bool
    let iCloudAvailability: ICloudAvailability
    @Binding var mediaServerSyncEnabled: Bool
    let statusMessage: String
    let onSyncNow: (() -> Void)?

    private var isICloudAvailable: Bool {
        iCloudAvailability == .available
    }

    var body: some View {
        Form {
            Section(uiText("免账号可选同步（默认关闭）", "Accountless Optional Sync (Off by Default)")) {
                Toggle(uiText("iCloud 同步（本地与 NAS/WebDAV）", "iCloud Sync (Local & NAS/WebDAV)"), isOn: $iCloudSyncEnabled)
                    .disabled(!isICloudAvailable)
                if iCloudAvailability == .missingEntitlement {
                    Text(uiText("当前签名未包含 iCloud KVS 权限（需使用可选配置 iCloudSync.xcconfig 启用），iCloud 同步已禁用。", "iCloud KVS entitlement is not included in this build (opt in with iCloudSync.xcconfig). iCloud sync is disabled."))
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if iCloudAvailability == .accountUnavailable {
                    Text(uiText("当前设备未登录 iCloud 账号或未启用 iCloud 服务，无法开启 iCloud 同步。", "No active iCloud account detected on this device. Sign in to iCloud to enable sync."))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Toggle(uiText("Emby / Jellyfin / Plex 进度与已看同步", "Emby / Jellyfin / Plex Progress & Watched Sync"), isOn: $mediaServerSyncEnabled)

                Text(uiText("无需登录 Orbiray 账号。iCloud 仅使用不含本机 UUID 的稳定路径键同步本地与 NAS/WebDAV 的进度、已看、待看/收藏与每片轨道偏好（过滤媒体服务器，不上传密码或 API 密钥）；Emby / Jellyfin / Plex 同步要求明确的登录用户或已填写的 User ID。", "No Orbiray account required. iCloud syncs Local and NAS/WebDAV state only using UUID-free cross-device keys (media servers excluded; never uploads credentials). Media server sync requires an explicit user identity."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !statusMessage.isEmpty || onSyncNow != nil {
                Section(uiText("同步状态", "Sync Status")) {
                    if !statusMessage.isEmpty {
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let onSyncNow {
                        Button(uiText("立即同步", "Sync Now"), action: onSyncNow)
                            .buttonStyle(.bordered)
                            .disabled(!(iCloudSyncEnabled && isICloudAvailable) && !mediaServerSyncEnabled)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(uiText("同步", "Sync"))
    }
}

extension View {
    @ViewBuilder
    func adaptiveTextFieldStyle() -> some View {
        #if os(tvOS)
        self
        #else
        self.textFieldStyle(.roundedBorder)
        #endif
    }
}

private extension MediaLanguage {
    var label: String {
        switch self {
        case .audio: uiText("音频", "Audio")
        case .subtitles: uiText("字幕", "Subtitles")
        case .metadata: uiText("元数据", "Metadata")
        case .artwork: uiText("封面", "Artwork")
        }
    }
}

private struct MediaLanguageSettings: View {
    @Environment(\.dismiss) private var dismiss
    @State private var editing: MediaLanguage?
    @State private var draft = "auto"
    @Environment(\.locale) private var locale

    private func name(_ code: String, native: Bool = false) -> String {
        switch code {
        case "auto": return uiText("自动", "Auto")
        case "original": return uiText("原产地语言", "Original language")
        case "off": return uiText("关闭", "Off")
        default:
            let display = native ? Locale(identifier: code) : locale
            return display.localizedString(forIdentifier: code) ?? code
        }
    }

    private func icon(_ symbol: String, _ label: String, orange: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.title2).frame(width: 44, height: 44)
                .background(orange ? Color.orbirayAccent : Color.white.opacity(0.14), in: Circle())
        }.accessibilityLabel(label)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                icon("chevron.left", uiText("返回", "Back")) { dismiss() }
                Spacer()
            }.overlay(Text(uiText("语言", "Language")).bold()).padding(.vertical)
            Divider()
            ForEach(MediaLanguage.allCases) { category in
                Button {
                    draft = category.selection
                    editing = category
                } label: {
                    HStack {
                        Text(category.label)
                        Spacer()
                        Text(name(category.selection)).foregroundStyle(Color.orbirayAccent)
                    }.frame(minHeight: 50).contentShape(Rectangle())
                }
                Divider()
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .sheet(item: $editing) { category in
            VStack(spacing: 0) {
                HStack {
                    icon("xmark", uiText("取消", "Cancel")) { editing = nil }
                    Spacer()
                    icon("checkmark", uiText("完成", "Done"), orange: true) {
                        UserDefaults.standard.set(draft, forKey: category.key)
                        editing = nil
                    }
                }.overlay(Text(category.label).bold()).padding()
                Divider()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        choices(category == .subtitles ? ["auto","off"] : category == .audio ? ["auto"] : ["auto","original"])
                        choices(["zh-CN","en-CN","el-CN"])
                        choices("da uk nb ru hr ca hu id tr ja ko en-US en-GB fr de es it pt pt-BR zh-TW zh-HK nl sv fi pl cs ar he hi th vi ro bg sk sl ms fa ta te bn et lv lt sr is fil ur".components(separatedBy: " "))
                    }
                }
            }
            .modifier(LanguagePanel())
        }
        .modifier(LanguagePanel())
    }

    @ViewBuilder private func choices(_ codes: [String]) -> some View {
        ForEach(codes, id: \.self) { code in
            Button { draft = code } label: {
                HStack {
                    Text(name(code, native: true))
                    Spacer()
                    if name(code) != name(code, native: true) { Text(name(code)).foregroundStyle(.secondary) }
                    if draft == code { Image(systemName: "checkmark").foregroundStyle(Color.orbirayAccent) }
                }.frame(minHeight: 50).contentShape(Rectangle())
            }.accessibilityAddTraits(draft == code ? .isSelected : [])
            Divider()
        }.padding(.horizontal, 20)
        Divider().padding(.top, 32)
    }
}

private struct LanguagePanel: ViewModifier {
    func body(content: Content) -> some View {
        content
            #if os(macOS)
            .frame(width: 480, height: 540)
            #endif
            #if !os(tvOS)
            .buttonStyle(.plain)
            #endif
            .foregroundStyle(.white).background(Color.black.ignoresSafeArea()).preferredColorScheme(.dark)
    }
}
