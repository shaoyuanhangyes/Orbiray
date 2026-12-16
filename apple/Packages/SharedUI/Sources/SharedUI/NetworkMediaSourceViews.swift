import SwiftUI
import VFSKit

#if os(macOS)
import AppKit
#else
import UIKit
#endif

public struct NetworkSourceEditorSheet: View {
    public let editingSource: NetworkMediaSourceConfig?
    public let hasExistingSecret: Bool
    public let onSave: (NetworkMediaSourceConfig, NetworkSourceSecret?, Bool) -> Void
    public let onCancel: () -> Void

    @State private var name: String
    @State private var protocolKind: VFSProtocolKind
    @State private var host: String
    @State private var portText: String
    @State private var useHTTPS: Bool
    @State private var shareName: String
    @State private var rootPath: String
    @State private var username: String
    @State private var domain: String
    @State private var remoteUserId: String
    @State private var password: String = ""
    @State private var apiToken: String = ""
    @State private var customHeadersText: String = ""
    @State private var clearExistingSecret: Bool = false

    private static let supportedProtocols: [VFSProtocolKind] = [
        .smb, .webdav, .http, .emby, .jellyfin, .plex
    ]

    public init(
        editingSource: NetworkMediaSourceConfig? = nil,
        hasExistingSecret: Bool = false,
        onSave: @escaping (NetworkMediaSourceConfig, NetworkSourceSecret?, Bool) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.editingSource = editingSource
        self.hasExistingSecret = hasExistingSecret
        self.onSave = onSave
        self.onCancel = onCancel

        _name = State(initialValue: editingSource?.name ?? "")
        _protocolKind = State(initialValue: editingSource?.protocolKind ?? .smb)
        _host = State(initialValue: editingSource?.host ?? "")
        _portText = State(initialValue: editingSource?.port.map(String.init) ?? "")
        _useHTTPS = State(initialValue: editingSource?.useHTTPS ?? false)
        _shareName = State(initialValue: editingSource?.shareName ?? "")
        _rootPath = State(initialValue: editingSource?.rootPath ?? "")
        _username = State(initialValue: editingSource?.username ?? "")
        _domain = State(initialValue: editingSource?.domain ?? "")
        _remoteUserId = State(initialValue: editingSource?.remoteUserId ?? "")
    }

    private var defaultPortPlaceholder: String {
        NetworkMediaSourceConfig.defaultPort(for: protocolKind, useHTTPS: useHTTPS).map(String.init) ?? ""
    }

    private var canSubmit: Bool {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return false }
        if protocolKind == .smb {
            let hasShare = !shareName.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).isEmpty
            let hasRoot = !rootPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).isEmpty
            return hasShare || hasRoot
        }
        return true
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("协议与基本信息") {
                    Picker("协议类型", selection: $protocolKind) {
                        ForEach(Self.supportedProtocols, id: \.self) { kind in
                            Text(Self.protocolLabel(kind)).tag(kind)
                        }
                    }

                    TextField("名称（可选，默认使用主机名）", text: $name)
                    TextField(hostPlaceholder, text: $host)
                        .autocorrectionDisabled()
                    HStack {
                        TextField("端口（默认 \(defaultPortPlaceholder)）", text: $portText)
                        if protocolKind != .smb {
                            Toggle("HTTPS", isOn: $useHTTPS)
                        }
                    }

                    if protocolKind == .smb {
                        TextField("共享名（Share，例如 media）", text: $shareName)
                            .autocorrectionDisabled()
                        TextField("子目录路径（可选，例如 Movies/4K）", text: $rootPath)
                            .autocorrectionDisabled()
                        TextField("域 / 工作组（可选）", text: $domain)
                            .autocorrectionDisabled()
                    } else if protocolKind == .webdav || protocolKind == .http {
                        TextField(
                            protocolKind == .http
                                ? "目录或直连流路径（可选，如 /videos 或 /live/index.m3u8）"
                                : "WebDAV 根路径（可选，如 /dav/movies）",
                            text: $rootPath
                        )
                        .autocorrectionDisabled()
                    } else if protocolKind == .emby || protocolKind == .jellyfin {
                        TextField("User ID（可选，留空自动识别）", text: $remoteUserId)
                            .autocorrectionDisabled()
                    }
                }

                Section {
                    if protocolKind != .plex {
                        TextField("用户名（可选）", text: $username)
                            .autocorrectionDisabled()
                        SecureField(
                            hasExistingSecret ? "密码（已存 Keychain，留空保持不变）" : "密码（可选）",
                            text: $password
                        )
                    }

                    if protocolKind != .smb {
                        SecureField(
                            tokenPlaceholder,
                            text: $apiToken
                        )
                    }

                    if protocolKind != .smb {
                        TextField("自定义请求头（可选，每行 Key: Value）", text: $customHeadersText, axis: .vertical)
                            .lineLimit(2...4)
                            .autocorrectionDisabled()
                    }

                    if editingSource != nil && hasExistingSecret {
                        Toggle("保存时清除已存储的 Keychain 凭据", isOn: $clearExistingSecret)
                    }
                } header: {
                    Text("认证与凭据（仅存本机 Keychain）")
                } footer: {
                    Text("密码、API Token 与自定义请求头仅保存在当前设备 Keychain，绝不上传服务端或明文展示。")
                        .font(.caption)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(editingSource == nil ? "添加网络媒体源" : "编辑网络媒体源")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        commit()
                    }
                    .disabled(!canSubmit)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 480)
        #endif
    }

    private var hostPlaceholder: String {
        switch protocolKind {
        case .smb: return "NAS 主机名或 IP（例如 192.168.1.10）"
        case .webdav: return "主机名或完整 URL（例如 https://nas.local:5006）"
        case .http: return "主机名或完整 URL（例如 http://192.168.1.10:8080）"
        case .emby: return "Emby 地址（例如 http://192.168.1.10:8096）"
        case .jellyfin: return "Jellyfin 地址（例如 http://192.168.1.10:8096）"
        case .plex: return "Plex 地址（例如 http://192.168.1.10:32400）"
        case .local: return "主机"
        }
    }

    private var tokenPlaceholder: String {
        switch protocolKind {
        case .plex:
            return hasExistingSecret ? "X-Plex-Token（已存 Keychain，留空保持不变）" : "X-Plex-Token（必填）"
        case .emby, .jellyfin:
            return hasExistingSecret ? "API Key / Token（已存 Keychain，留空保持不变）" : "API Key / Token（或使用上方用户名密码）"
        default:
            return hasExistingSecret ? "Bearer Token（已存 Keychain，留空保持不变）" : "Bearer Token（可选）"
        }
    }

    private func commit() {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmedName.isEmpty ? trimmedHost : trimmedName
        let parsedPort = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines))

        let config = NetworkMediaSourceConfig(
            id: editingSource?.id ?? UUID().uuidString,
            name: resolvedName,
            protocolKind: protocolKind,
            host: trimmedHost,
            port: parsedPort,
            useHTTPS: useHTTPS || trimmedHost.lowercased().hasPrefix("https://"),
            shareName: shareName.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")),
            rootPath: rootPath.trimmingCharacters(in: .whitespacesAndNewlines),
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            domain: domain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : domain.trimmingCharacters(in: .whitespacesAndNewlines),
            remoteUserId: remoteUserId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : remoteUserId.trimmingCharacters(in: .whitespacesAndNewlines),
            isSyncedWithBackend: editingSource?.isSyncedWithBackend ?? false,
            createdAt: editingSource?.createdAt ?? Date()
        )

        let parsedHeaders = Self.parseHeaders(customHeadersText)
        let secret = NetworkSourceSecret(
            password: password.isEmpty ? nil : password,
            apiToken: apiToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : apiToken.trimmingCharacters(in: .whitespacesAndNewlines),
            customHeaders: parsedHeaders
        )
        let keepExisting = !clearExistingSecret && secret.isEmpty
        onSave(config, secret.isEmpty ? nil : secret, keepExisting)
    }

    public static func protocolLabel(_ kind: VFSProtocolKind) -> String {
        switch kind {
        case .smb: return "SMB (SMB2/3)"
        case .webdav: return "WebDAV"
        case .http: return "HTTP / HLS"
        case .emby: return "Emby"
        case .jellyfin: return "Jellyfin"
        case .plex: return "Plex"
        case .local: return "本地"
        }
    }

    private static func parseHeaders(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty && !value.isEmpty {
                result[key] = value
            }
        }
        return result
    }
}

public struct RemoteSourceBrowserView: View {
    public let source: NetworkMediaSourceConfig
    public let breadcrumbs: [(title: String, path: String)]
    public let entries: [VFSEntry]
    public let isLoading: Bool
    public let errorMessage: String?
    public let onOpenDirectory: (VFSEntry) -> Void
    public let onPlayEntry: (VFSEntry) -> Void
    public let onNavigateUp: () -> Void
    public let onSelectBreadcrumb: (Int) -> Void
    public let onRefresh: () -> Void
    public let onClose: () -> Void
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
        source: NetworkMediaSourceConfig,
        breadcrumbs: [(title: String, path: String)],
        entries: [VFSEntry],
        isLoading: Bool,
        errorMessage: String?,
        onOpenDirectory: @escaping (VFSEntry) -> Void,
        onPlayEntry: @escaping (VFSEntry) -> Void,
        onNavigateUp: @escaping () -> Void,
        onSelectBreadcrumb: @escaping (Int) -> Void,
        onRefresh: @escaping () -> Void,
        onClose: @escaping () -> Void,
        onLoadEntryMetadata: ((VFSEntry, [VFSEntry]) async -> VideoEntryDetailMetadata?)? = nil,
        onLoadSiblingPoster: ((VFSEntry) async -> Data?)? = nil,
        onLoadCardInfo: ((VFSEntry) async -> FolderPosterCardInfo)? = nil,
        onLoadEpisodeStill: ((VFSEntry, Int, Int, String?) async -> Data?)? = nil,
        onSearchMetadataCandidates: ((String, String) async -> [MetadataSearchCandidate])? = nil,
        onApplyMetadataCandidate: ((MetadataSearchCandidate, VFSEntry) async -> VideoEntryDetailMetadata?)? = nil,
        onInvalidateMetadata: ((VFSEntry) async -> Void)? = nil
    ) {
        self.source = source
        self.breadcrumbs = breadcrumbs
        self.entries = entries
        self.isLoading = isLoading
        self.errorMessage = errorMessage
        self.onOpenDirectory = onOpenDirectory
        self.onPlayEntry = onPlayEntry
        self.onNavigateUp = onNavigateUp
        self.onSelectBreadcrumb = onSelectBreadcrumb
        self.onRefresh = onRefresh
        self.onClose = onClose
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
                VideoEntryDetailView(
                    entry: entry,
                    siblingEntries: entries,
                    sourceLabel: source.name,
                    folderTitle: breadcrumbs.last?.title ?? source.name,
                    onBack: {
                        let shouldPopDir = isAutoEnteredDetail
                        selectedEntry = nil
                        isAutoEnteredDetail = false
                        if shouldPopDir && breadcrumbs.count > 1 {
                            onNavigateUp()
                        }
                    },
                    onPlay: { chosen in
                        onPlayEntry(chosen)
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
        .onChange(of: breadcrumbs.map(\.path)) { _, _ in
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

    /// 若当前点进的子目录仅包含 1 部影片或一整季电视剧（无子目录），自动直接进入详情页。
    private func autoEnterDetailIfSingleItemFolder(_ list: [VFSEntry]) {
        guard !isLoading, selectedEntry == nil, breadcrumbs.count > 1 else { return }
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
            // Infuse 风格顶部栏：左返回 + 标题，右刷新 + 网格/列表切换
            HStack(spacing: 12) {
                Button(action: breadcrumbs.count > 1 ? onNavigateUp : onClose) {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                        Text(breadcrumbs.last?.title ?? source.name)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.94))
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)

                if breadcrumbs.count > 1 {
                    Button(action: onClose) {
                        Text("源列表")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                HStack(spacing: 14) {
                    Button(action: onRefresh) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .buttonStyle(.plain)
                    .help("刷新目录")

                    Button {
                        isGridView.toggle()
                    } label: {
                        Image(systemName: isGridView ? "list.bullet" : "square.grid.2x2")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .buttonStyle(.plain)
                    .help(isGridView ? "切换为列表视图" : "切换为海报网格")
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 38)
            .background(Color(white: 0.08))
            .overlay(alignment: .bottom) {
                Rectangle().fill(.white.opacity(0.08)).frame(height: 0.5)
            }

            if let errorMessage {
                HStack(spacing: 10) {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("重试", action: onRefresh)
                        .buttonStyle(.bordered)
                }
                .padding(12)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 20)
                .padding(.top, 12)
            }

            if isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在连接并读取远端目录…")
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.6))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if displayEntries.isEmpty && errorMessage == nil {
                ContentUnavailableView(
                    "当前目录为空",
                    systemImage: "folder",
                    description: Text("未发现子目录或可播放媒体条目。")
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
                    HStack(spacing: 12) {
                        Image(systemName: entry.isDirectory ? "folder.fill" : (entry.isPlayableVideo ? "play.rectangle.fill" : "doc"))
                            .foregroundStyle(entry.isDirectory ? .blue : (entry.isPlayableVideo ? .green : .secondary))
                            .frame(width: 22)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name)
                                .font(.body)
                                .lineLimit(1)
                            if !entry.isDirectory {
                                HStack(spacing: 8) {
                                    if entry.size > 0 {
                                        Text(ByteCountFormatter.string(fromByteCount: Int64(min(entry.size, UInt64(Int64.max))), countStyle: .file))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(entry.contentType)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }

                        Spacer()

                        if entry.isDirectory || entry.isPlayableVideo {
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if entry.isDirectory {
                            onOpenDirectory(entry)
                        } else if entry.isPlayableVideo {
                            isAutoEnteredDetail = false
                            selectedEntry = entry
                        }
                    }
                }
            }
        }
        .background(Color(white: 0.08))
    }
}

/// 文件夹海报网格共用工具：识别单片/单季目录并渲染 Infuse 2:3 竖版海报卡片。
public enum FolderPosterGridHelper {
    /// 常见附属字幕/花絮/系统隐藏目录，不影响单片或单季文件夹的判定。
    private static let ignorableAuxiliaryDirNames: Set<String> = [
        "subs", "subtitles", "subtitle", "sub", "extras", "extra",
        "featurettes", "sample", "samples", "behind the scenes",
        "deleted scenes", "trailers", "artwork", "extrafanart", "extrathumbs"
    ]

    /// 判断目录是否为「仅含 1 部影片」或「仅含一整季电视剧」的叶子媒体目录；若是，返回应展示详情的主视频。
    /// 若目录下包含其他媒体子文件夹，或包含多部独立非剧集影片，则返回 `nil`（判定为普通分类/收纳文件夹，不参与刮削）。
    public static func autoDetailPrimaryVideo(in entries: [VFSEntry]) -> VFSEntry? {
        let meaningfulSubdirs = entries.filter { entry in
            guard entry.isDirectory else { return false }
            let lower = entry.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.hasPrefix(".") || lower.hasPrefix("@") { return false }
            if ignorableAuxiliaryDirNames.contains(lower) { return false }
            return true
        }
        guard meaningfulSubdirs.isEmpty else { return nil }

        let videos = entries.filter { !$0.isDirectory && $0.isPlayableVideo }
        guard !videos.isEmpty else { return nil }
        if videos.count == 1 {
            return videos[0]
        }
        // 多集目录：若大部分视频文件名含季/集特征（S01E01 / E01 / 第01集 / EP01），视为一整季电视剧
        let episodeMatches = videos.filter { VideoFilenameMetadataParser.extractSeasonEpisode(from: $0) != nil }
        if episodeMatches.count * 2 >= videos.count {
            let sorted = videos.sorted { lhs, rhs in
                let lse = VideoFilenameMetadataParser.extractSeasonEpisode(from: lhs)
                let rse = VideoFilenameMetadataParser.extractSeasonEpisode(from: rhs)
                if let l = lse, let r = rse {
                    if l.season != r.season { return l.season < r.season }
                    if l.episode != r.episode { return l.episode < r.episode }
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            return sorted.first
        }
        // 多部独立电影放在同一文件夹 -> 视为合集文件夹，不对应单一影片
        return nil
    }

    public static func subtitleLabel(for entry: VFSEntry, scrapedYear: String? = nil) -> String? {
        let name = entry.name
        if !entry.isDirectory, let episode = VideoFilenameMetadataParser.extractSeasonEpisode(from: entry) {
            return "第 \(episode.season) 季 · 第 \(episode.episode) 集"
        }
        if let season = TMDBMetadataCacheService.explicitSeason(in: name) {
            return "第 \(season) 季"
        }
        if let scrapedYear, !scrapedYear.isEmpty {
            return scrapedYear
        }
        if let year = VideoFilenameMetadataParser.parse(filename: name).year {
            return year
        }
        return entry.isDirectory ? "文件夹" : VideoFilenameMetadataParser.parse(filename: name).resolution
    }
}

public struct FolderPosterCard: View {
    public let entry: VFSEntry
    public let cardInfo: FolderPosterCardInfo?

    public init(entry: VFSEntry, posterData: Data?) {
        self.entry = entry
        self.cardInfo = posterData.map { FolderPosterCardInfo(posterData: $0) }
    }

    public init(entry: VFSEntry, cardInfo: FolderPosterCardInfo?) {
        self.entry = entry
        self.cardInfo = cardInfo
    }

    private var isPlainCollectionFolder: Bool {
        entry.isDirectory && (cardInfo?.isCollectionFolder == true || (cardInfo == nil))
    }

    private var cleanTitle: String {
        if cardInfo?.isCollectionFolder == true {
            return entry.name
        }
        if let scraped = cardInfo?.displayTitle, !scraped.isEmpty {
            return scraped
        }
        return entry.isDirectory ? entry.name : TMDBMetadataCacheService.extractSearchQuery(from: entry.name).title
    }

    private var subtitleText: String {
        if let override = cardInfo?.subtitleOverride, !override.isEmpty {
            return override
        }
        if cardInfo?.isCollectionFolder == true {
            return "文件夹"
        }
        return FolderPosterGridHelper.subtitleLabel(for: entry, scrapedYear: cardInfo?.year) ?? " "
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .topTrailing) {
                // 使用固定 2:3 的基底容器 + overlay + clipped，彻底避免不同原图尺寸撑大网格列宽或高度
                Color(white: 0.14)
                    .aspectRatio(2.0 / 3.0, contentMode: .fit)
                    .overlay {
                        if let posterData = cardInfo?.posterData,
                           cardInfo?.isCollectionFolder != true,
                           let img = decodeImage(from: posterData) {
                            img
                                .resizable()
                                .scaledToFill()
                        } else {
                            LinearGradient(
                                colors: [Color(white: 0.21), Color(white: 0.13)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                            .overlay {
                                VStack(spacing: 10) {
                                    Image(systemName: entry.isDirectory ? "folder.fill" : "film")
                                        .font(.system(size: entry.isDirectory ? 40 : 32, weight: .light))
                                        .foregroundStyle(entry.isDirectory ? Color.white.opacity(0.42) : Color.white.opacity(0.32))
                                    Text(cleanTitle)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.white.opacity(0.65))
                                        .multilineTextAlignment(.center)
                                        .lineLimit(2)
                                        .padding(.horizontal, 10)
                                }
                            }
                        }
                    }
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(.white.opacity(0.1), lineWidth: 0.6)
                    )

                // 仅实际影片或单片/单季影片目录显示 Infuse 同款右上角橙色未看折角；普通收纳文件夹不显示
                if !isPlainCollectionFolder {
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: 0))
                        path.addLine(to: CGPoint(x: 18, y: 0))
                        path.addLine(to: CGPoint(x: 18, y: 18))
                        path.closeSubpath()
                    }
                    .fill(Color.orange)
                    .frame(width: 18, height: 18)
                    .clipShape(RoundedRectangle(cornerRadius: 2))
                    .padding(2)
                }
            }

            Text(cleanTitle)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.94))
                .lineLimit(1)

            HStack(spacing: 6) {
                Text(subtitleText).foregroundStyle(.white.opacity(0.6))
                if cardInfo?.needsReview == true {
                    Label("待确认", systemImage: "questionmark.circle")
                        .foregroundStyle(.orange)
                        .help("请在快捷菜单中选择「修改元数据 / 重新匹配」")
                }
            }
            .font(.system(size: 11))
            .lineLimit(1)
        }
        .contentShape(Rectangle())
    }

    private func decodeImage(from data: Data) -> Image? {
        #if os(macOS)
        guard let nsImage = NSImage(data: data) else { return nil }
        return Image(nsImage: nsImage)
        #else
        guard let uiImage = UIImage(data: data) else { return nil }
        return Image(uiImage: uiImage)
        #endif
    }
}
