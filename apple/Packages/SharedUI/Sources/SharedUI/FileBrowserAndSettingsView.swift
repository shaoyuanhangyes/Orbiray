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
    public let onLoadEpisodeStill: ((VFSEntry, Int, Int, String?) async -> Data?)?
    public let onSearchMetadataCandidates: ((String, String) async -> [MetadataSearchCandidate])?
    public let onApplyMetadataCandidate: ((MetadataSearchCandidate, VFSEntry) async -> VideoEntryDetailMetadata?)?
    public let onInvalidateMetadata: ((VFSEntry) async -> Void)?

    @State private var selectedEntry: VFSEntry?
    @State private var isAutoEnteredDetail: Bool = false
    @State private var isGridView: Bool = true
    @State private var entryCardInfos: [String: FolderPosterCardInfo] = [:]
    @State private var editingMetadataEntry: VFSEntry?

    public init(
        title: String = "文件直连",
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
        onLoadEpisodeStill: ((VFSEntry, Int, Int, String?) async -> Data?)? = nil,
        onSearchMetadataCandidates: ((String, String) async -> [MetadataSearchCandidate])? = nil,
        onApplyMetadataCandidate: ((MetadataSearchCandidate, VFSEntry) async -> VideoEntryDetailMetadata?)? = nil,
        onInvalidateMetadata: ((VFSEntry) async -> Void)? = nil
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
    }

    public var body: some View {
        DetailSlide(visible: selectedEntry != nil) {
            directoryListView
        } detail: {
            if let entry = selectedEntry {
                let folderName = currentPath.split(separator: "/").last.map(String.init) ?? title
                VideoEntryDetailView(
                    entry: entry,
                    siblingEntries: entries,
                    sourceLabel: "本机",
                    folderTitle: folderName,
                    onBack: {
                        let shouldPopDir = isAutoEnteredDetail
                        selectedEntry = nil
                        isAutoEnteredDetail = false
                        if shouldPopDir && !currentPath.isEmpty {
                            onNavigateUp()
                        }
                    },
                    onPlay: { chosen in
                        onPlayFile(chosen)
                    },
                    onLoadMetadata: onLoadEntryMetadata,
                    onLoadSiblingPoster: onLoadSiblingPoster,
                    onLoadEpisodeStill: onLoadEpisodeStill,
                    onSearchMetadataCandidates: onSearchMetadataCandidates,
                    onApplyMetadataCandidate: onApplyMetadataCandidate,
                    onInvalidateMetadata: onInvalidateMetadata
                )
            }
        }
        .sheet(item: $editingMetadataEntry) { targetEntry in
            MetadataMatchEditorSheet(
                entry: targetEntry,
                onSearch: { keyword, filter in
                    await onSearchMetadataCandidates?(keyword, filter) ?? []
                },
                onSelectCandidate: { candidate in
                    let updated = await onApplyMetadataCandidate?(candidate, targetEntry)
                    if let updated {
                        entryCardInfos[targetEntry.relativePath] = FolderPosterCardInfo(
                            posterData: updated.posterData ?? updated.backdropData,
                            year: updated.year,
                            displayTitle: updated.displayTitle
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

    private var displayEntries: [VFSEntry] {
        entries.filter { $0.isDirectory || $0.isPlayableVideo }
    }

    private var directoryListView: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                if !currentPath.isEmpty {
                    Button(action: onNavigateUp) {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.75))
                            Text(currentPath.split(separator: "/").last.map(String.init) ?? title)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.94))
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.94))
                }

                Spacer()

                HStack(spacing: 14) {
                    if let onPickLocalFolder {
                        Button("选择目录", action: onPickLocalFolder)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    Button {
                        isGridView.toggle()
                    } label: {
                        Image(systemName: isGridView ? "list.bullet" : "square.grid.2x2")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 38)
            .background(Color(white: 0.08))
            .overlay(alignment: .bottom) {
                Rectangle().fill(.white.opacity(0.08)).frame(height: 0.5)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
            }

            if isLoading {
                ProgressView("加载目录中…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if displayEntries.isEmpty {
                ContentUnavailableView(
                    "空目录",
                    systemImage: "folder",
                    description: Text("选择本地文件夹或配置媒体源后即可浏览海报与播放。")
                )
            } else if isGridView {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 148, maximum: 176), spacing: 18)],
                        alignment: .leading,
                        spacing: 22
                    ) {
                        ForEach(displayEntries) { entry in
                            FolderPosterCard(
                                entry: entry,
                                cardInfo: entryCardInfos[entry.relativePath]
                            )
                            .onTapGesture {
                                if entry.isDirectory {
                                    onOpenDirectory(entry)
                                } else if entry.isPlayableVideo {
                                    isAutoEnteredDetail = false
                                    selectedEntry = entry
                                }
                            }
                            .contextMenu {
                                let isCollection = entryCardInfos[entry.relativePath]?.isCollectionFolder == true
                                if !isCollection, onSearchMetadataCandidates != nil && onApplyMetadataCandidate != nil {
                                    Button {
                                        editingMetadataEntry = entry
                                    } label: {
                                        Label("修改元数据 / 重新匹配…", systemImage: "magnifyingglass")
                                    }
                                }
                                if !isCollection, let onInvalidateMetadata {
                                    Button {
                                        Task {
                                            await onInvalidateMetadata(entry)
                                            entryCardInfos.removeValue(forKey: entry.relativePath)
                                            if let infoLoader = onLoadCardInfo {
                                                entryCardInfos[entry.relativePath] = await infoLoader(entry)
                                            } else if let loader = onLoadSiblingPoster,
                                                      let data = await loader(entry) {
                                                entryCardInfos[entry.relativePath] = FolderPosterCardInfo(posterData: data)
                                            }
                                        }
                                    } label: {
                                        Label("清除缓存并重新刮削", systemImage: "arrow.clockwise")
                                    }
                                }
                            }
                            .task(id: entry.relativePath) {
                                guard entryCardInfos[entry.relativePath] == nil else { return }
                                if let infoLoader = onLoadCardInfo {
                                    entryCardInfos[entry.relativePath] = await infoLoader(entry)
                                } else if let loader = onLoadSiblingPoster,
                                          let data = await loader(entry) {
                                    entryCardInfos[entry.relativePath] = FolderPosterCardInfo(posterData: data)
                                }
                            }
                        }
                    }
                    .padding(22)
                }
            } else {
                List(entries) { entry in
                    Button {
                        if entry.isDirectory {
                            onOpenDirectory(entry)
                        } else if entry.isPlayableVideo {
                            isAutoEnteredDetail = false
                            selectedEntry = entry
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: entry.isDirectory ? "folder.fill" : (entry.isPlayableVideo ? "film" : "doc"))
                                .foregroundStyle(entry.isDirectory ? .blue : .secondary)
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
                }
            }
        }
        .background(Color(white: 0.08))
    }
}

public struct SettingsView: View {
    @Binding public var serverBaseURL: String
    @Binding public var preferNativeDolbyMode: Bool
    public let signedInUsername: String?
    public let isAuthBusy: Bool
    public let authErrorMessage: String?
    public let authStatusMessage: String?
    public let isRealtimeSyncConnected: Bool
    public let mpvAvailable: Bool
    public let pendingOfflineEventsCount: Int
    public let conflicts: [ProgressConflictRecord]
    public let onRestoreSession: (() -> Void)?
    public let onLogin: (String, String) -> Void
    public let onRegister: (String, String) -> Void
    public let onLogout: () -> Void
    public let onSyncNow: () -> Void
    public let onResolveConflictUseServer: (String) -> Void
    public let onResolveConflictForceLocal: (ProgressConflictRecord) -> Void
    public let onResetServerURL: () -> Void
    public let hasSavedTMDBAPIKey: Bool
    public let metadataCacheSummary: String
    public let onSaveTMDBAPIKey: (String) -> Void
    public let onClearTMDBAPIKey: () -> Void
    public let onClearMetadataCache: () -> Void

    @State private var usernameInput: String = ""
    @State private var passwordInput: String = ""
    @State private var tmdbAPIKeyInput: String = ""

    public init(
        serverBaseURL: Binding<String>,
        preferNativeDolbyMode: Binding<Bool>,
        signedInUsername: String? = nil,
        isAuthBusy: Bool = false,
        authErrorMessage: String? = nil,
        authStatusMessage: String? = nil,
        isRealtimeSyncConnected: Bool = false,
        mpvAvailable: Bool,
        pendingOfflineEventsCount: Int,
        conflicts: [ProgressConflictRecord] = [],
        onRestoreSession: (() -> Void)? = nil,
        onLogin: @escaping (String, String) -> Void = { _, _ in },
        onRegister: @escaping (String, String) -> Void = { _, _ in },
        onLogout: @escaping () -> Void = {},
        onSyncNow: @escaping () -> Void,
        onResolveConflictUseServer: @escaping (String) -> Void = { _ in },
        onResolveConflictForceLocal: @escaping (ProgressConflictRecord) -> Void = { _ in },
        onResetServerURL: @escaping () -> Void = {},
        hasSavedTMDBAPIKey: Bool = false,
        metadataCacheSummary: String = "尚未缓存影片元数据",
        onSaveTMDBAPIKey: @escaping (String) -> Void = { _ in },
        onClearTMDBAPIKey: @escaping () -> Void = {},
        onClearMetadataCache: @escaping () -> Void = {}
    ) {
        self._serverBaseURL = serverBaseURL
        self._preferNativeDolbyMode = preferNativeDolbyMode
        self.signedInUsername = signedInUsername
        self.isAuthBusy = isAuthBusy
        self.authErrorMessage = authErrorMessage
        self.authStatusMessage = authStatusMessage
        self.isRealtimeSyncConnected = isRealtimeSyncConnected
        self.mpvAvailable = mpvAvailable
        self.pendingOfflineEventsCount = pendingOfflineEventsCount
        self.conflicts = conflicts
        self.onRestoreSession = onRestoreSession
        self.onLogin = onLogin
        self.onRegister = onRegister
        self.onLogout = onLogout
        self.onSyncNow = onSyncNow
        self.onResolveConflictUseServer = onResolveConflictUseServer
        self.onResolveConflictForceLocal = onResolveConflictForceLocal
        self.onResetServerURL = onResetServerURL
        self.hasSavedTMDBAPIKey = hasSavedTMDBAPIKey
        self.metadataCacheSummary = metadataCacheSummary
        self.onSaveTMDBAPIKey = onSaveTMDBAPIKey
        self.onClearTMDBAPIKey = onClearTMDBAPIKey
        self.onClearMetadataCache = onClearMetadataCache
    }

    public var body: some View {
        Form {
            Section("账号与多端同步（未登录仍可本地直播放）") {
                if let username = signedInUsername {
                    HStack {
                        Label("已登录：\(username)", systemImage: "person.crop.circle.badge.checkmark")
                            .font(.headline)
                        Spacer()
                        Button("退出登录", role: .destructive, action: onLogout)
                            .disabled(isAuthBusy)
                    }

                    HStack {
                        Text("实时同步（WebSocket）")
                        Spacer()
                        Label(
                            isRealtimeSyncConnected ? "已连接" : "重连中 / 离线",
                            systemImage: isRealtimeSyncConnected ? "bolt.horizontal.circle.fill" : "wifi.slash"
                        )
                        .font(.caption)
                        .foregroundStyle(isRealtimeSyncConnected ? .green : .secondary)
                    }
                } else {
                    if let onRestoreSession {
                        Button("从钥匙串恢复登录", action: onRestoreSession).disabled(isAuthBusy)
                    }
                    TextField("用户名", text: $usernameInput)
                        .adaptiveTextFieldStyle()
                    SecureField("密码（至少 8 位）", text: $passwordInput)
                        .adaptiveTextFieldStyle()

                    HStack(spacing: 12) {
                        Button("登录") {
                            onLogin(usernameInput.trimmingCharacters(in: .whitespacesAndNewlines), passwordInput)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isAuthBusy || usernameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || passwordInput.count < 8)

                        Button("注册新账号") {
                            onRegister(usernameInput.trimmingCharacters(in: .whitespacesAndNewlines), passwordInput)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isAuthBusy || usernameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || passwordInput.count < 8)

                        if isAuthBusy {
                            ProgressView().controlSize(.small)
                        }
                    }

                    Text("首次使用默认连接本机服务（127.0.0.1:8787），刷新令牌安全保存在系统 Keychain。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let authErrorMessage {
                    Label(authErrorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                } else if let authStatusMessage {
                    Label(authStatusMessage, systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Section("离线进度队列与冲突") {
                HStack {
                    Text("待同步进度事件")
                    Spacer()
                    Text("\(pendingOfflineEventsCount)")
                        .foregroundStyle(.secondary)
                    Button("立即同步", action: onSyncNow)
                        .disabled(signedInUsername == nil)
                }

                if !conflicts.isEmpty {
                    ForEach(conflicts, id: \.localEvent.eventId) { conflict in
                        VStack(alignment: .leading, spacing: 6) {
                            Text("进度冲突（文件 ID：\(conflict.localEvent.itemId)）")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                            Text("本地：\(Int(conflict.localEvent.positionSec))s ｜ 云端：\(Int(conflict.serverProgress?.positionSec ?? 0))s（rev \(conflict.serverProgress?.revision ?? 0)）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 10) {
                                Button("保留云端") {
                                    onResolveConflictUseServer(conflict.localEvent.eventId)
                                }
                                .buttonStyle(.bordered)
                                Button("以本地覆盖") {
                                    onResolveConflictForceLocal(conflict)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }

            Section("TMDB 元数据刮削与本地缓存（保存在用户数据目录）") {
                SecureField(
                    hasSavedTMDBAPIKey ? "已保存在 Keychain（输入新 Key 可覆盖）" : "输入 TMDB API Key 或 Read Access Token",
                    text: $tmdbAPIKeyInput
                )
                .adaptiveTextFieldStyle()

                HStack(spacing: 12) {
                    Button("保存 TMDB Key") {
                        let key = tmdbAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !key.isEmpty {
                            onSaveTMDBAPIKey(key)
                            tmdbAPIKeyInput = ""
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(tmdbAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if hasSavedTMDBAPIKey {
                        Button("清除 Key", role: .destructive, action: onClearTMDBAPIKey)
                            .buttonStyle(.bordered)
                    }
                }

                HStack {
                    Text(metadataCacheSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("清空缓存", action: onClearMetadataCache)
                        .buttonStyle(.bordered)
                }

                Text("刮削的海报、背景图、评分与演员表均持久化保存在本机用户数据目录，二次打开零网络秒加载。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("服务端地址（高级）") {
                HStack {
                    TextField("API 基址", text: $serverBaseURL)
                        .adaptiveTextFieldStyle()
                        .disabled(signedInUsername != nil)
                    Button("恢复默认", action: onResetServerURL)
                        .disabled(signedInUsername != nil)
                }
                if signedInUsername != nil {
                    Text("已登录会话绑定当前服务端地址；如需切换服务，请先退出登录。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("播放内核") {
                HStack {
                    Text("LGPL 动态 libmpv")
                    Spacer()
                    Text(mpvAvailable ? "已加载（动态框架）" : "未检测到动态框架（自动使用 AVFoundation）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("原生杜比模式（MP4/MOV 优先 AVPlayer）", isOn: $preferNativeDolbyMode)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("设置")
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
