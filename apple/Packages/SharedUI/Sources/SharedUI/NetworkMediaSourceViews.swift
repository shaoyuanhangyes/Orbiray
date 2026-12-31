import CorePlayer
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
    @State private var smbDialectVersion: SMBDialectVersion
    @State private var smbRequireEncryption: Bool
    @State private var smbRequireSigning: Bool
    @State private var remoteUserId: String
    @State private var password: String = ""
    @State private var apiToken: String = ""
    @State private var customHeadersText: String = ""
    @State private var clearExistingSecret: Bool = false

    private static let supportedProtocols: [VFSProtocolKind] = [
        .smb, .webdav, .http, .emby, .jellyfin, .plex
    ]

    public init(
        initialKind: VFSProtocolKind = .smb,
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
        _protocolKind = State(initialValue: editingSource?.protocolKind ?? initialKind)
        _host = State(initialValue: editingSource?.host ?? "")
        _portText = State(initialValue: editingSource?.port.map(String.init) ?? "")
        _useHTTPS = State(initialValue: editingSource?.useHTTPS ?? false)
        _shareName = State(initialValue: editingSource?.shareName ?? "")
        _rootPath = State(initialValue: editingSource?.rootPath ?? "")
        _username = State(initialValue: editingSource?.username ?? "")
        _domain = State(initialValue: editingSource?.domain ?? "")
        _smbDialectVersion = State(initialValue: editingSource?.smbDialectVersion ?? .auto)
        _smbRequireEncryption = State(initialValue: editingSource?.smbRequireEncryption ?? false)
        _smbRequireSigning = State(initialValue: editingSource?.smbRequireSigning ?? false)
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
                Section(uiText("协议与基本信息")) {
                    Picker(uiText("协议类型"), selection: $protocolKind) {
                        ForEach(Self.supportedProtocols, id: \.self) { kind in
                            Text(Self.protocolLabel(kind)).tag(kind)
                        }
                    }

                    TextField(uiText("名称（可选，默认使用主机名）"), text: $name)
                    TextField(hostPlaceholder, text: $host)
                        .autocorrectionDisabled()
                    HStack {
                        TextField(uiText("端口（默认 \(defaultPortPlaceholder)）", "Port (default \(defaultPortPlaceholder))"), text: $portText)
                        if protocolKind != .smb {
                            Toggle("HTTPS", isOn: $useHTTPS)
                        }
                    }

                    if protocolKind == .smb {
                        TextField(uiText("共享名（Share，例如 media）"), text: $shareName)
                            .autocorrectionDisabled()
                        TextField(uiText("子目录路径（可选，例如 Movies/4K）"), text: $rootPath)
                            .autocorrectionDisabled()
                        TextField(uiText("域 / 工作组（可选）"), text: $domain)
                            .autocorrectionDisabled()
                        Picker(uiText("SMB 协议版本", "SMB Version"), selection: $smbDialectVersion) {
                            ForEach(SMBDialectVersion.allCases) { ver in
                                Text(ver.displayName).tag(ver)
                            }
                        }
                        Toggle(uiText("SMB3 传输加密 (Seal)", "SMB3 Encryption (Seal)"), isOn: $smbRequireEncryption)
                        Toggle(uiText("要求 SMB 签名 (Sign)", "Require SMB Signing"), isOn: $smbRequireSigning)
                    } else if protocolKind == .webdav || protocolKind == .http {
                        TextField(
                            protocolKind == .http
                                ? uiText("目录或直连流路径（可选，如 /videos 或 /live/index.m3u8）")
                                : uiText("WebDAV 根路径（可选，如 /dav/movies）"),
                            text: $rootPath
                        )
                        .autocorrectionDisabled()
                    } else if protocolKind == .emby || protocolKind == .jellyfin || protocolKind == .plex {
                        TextField(
                            protocolKind == .plex
                                ? uiText("账户标识 / User ID（可选，用于明确同步身份）", "Account / User ID (optional, for explicit sync identity)")
                                : uiText("User ID（使用 API Token 同步时必填）", "User ID (required for API Token sync)"),
                            text: $remoteUserId
                        )
                            .autocorrectionDisabled()
                    }
                }

                Section {
                    if protocolKind != .plex {
                        TextField(uiText("用户名（可选）"), text: $username)
                            .autocorrectionDisabled()
                        SecureField(
                            hasExistingSecret ? uiText("密码（已存 Keychain，留空保持不变）") : uiText("密码（可选）"),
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
                        TextField(uiText("自定义请求头（可选，每行 Key: Value）"), text: $customHeadersText, axis: .vertical)
                            .lineLimit(2...4)
                            .autocorrectionDisabled()
                    }

                    if editingSource != nil && hasExistingSecret {
                        Toggle(uiText("保存时清除已存储的 Keychain 凭据"), isOn: $clearExistingSecret)
                    }
                } header: {
                    Text(uiText("认证与凭据（仅存本机 Keychain）"))
                } footer: {
                    Text(uiText("密码、API Token 与自定义请求头仅保存在当前设备 Keychain，绝不上传服务端或明文展示。"))
                        .font(.caption)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(editingSource == nil ? uiText("添加网络媒体源") : uiText("编辑网络媒体源"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(uiText("取消"), action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(uiText("保存")) {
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
        case .smb: return uiText("NAS 主机名或 IP（例如 192.168.1.10）", "NAS Hostname or IP (e.g. 192.168.1.10)")
        case .webdav: return uiText("主机名或完整 URL（例如 https://nas.local:5006）", "Host or URL (e.g. https://nas.local:5006)")
        case .http: return uiText("主机名或完整 URL（例如 http://192.168.1.10:8080）", "Host or URL (e.g. http://192.168.1.10:8080)")
        case .emby: return uiText("Emby 地址（例如 http://192.168.1.10:8096）", "Emby Server URL (e.g. http://192.168.1.10:8096)")
        case .jellyfin: return uiText("Jellyfin 地址（例如 http://192.168.1.10:8096）", "Jellyfin Server URL (e.g. http://192.168.1.10:8096)")
        case .plex: return uiText("Plex 地址（例如 http://192.168.1.10:32400）", "Plex Server URL (e.g. http://192.168.1.10:32400)")
        case .local: return uiText("主机", "Host")
        }
    }

    private var tokenPlaceholder: String {
        switch protocolKind {
        case .plex:
            return hasExistingSecret ? uiText("X-Plex-Token（已存 Keychain，留空保持不变）") : uiText("X-Plex-Token（必填）")
        case .emby, .jellyfin:
            return hasExistingSecret ? uiText("API Key / Token（已存 Keychain，留空保持不变）") : uiText("API Key / Token（或使用上方用户名密码）")
        default:
            return hasExistingSecret ? uiText("Bearer Token（已存 Keychain，留空保持不变）") : uiText("Bearer Token（可选）")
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
            smbDialectVersion: protocolKind == .smb && smbDialectVersion != .auto ? smbDialectVersion : nil,
            smbRequireEncryption: protocolKind == .smb && smbRequireEncryption ? true : nil,
            smbRequireSigning: protocolKind == .smb && smbRequireSigning ? true : nil,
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
    public let onPlayFromBeginning: ((VFSEntry) -> Void)?
    public let onNavigateUp: () -> Void
    public let onSelectBreadcrumb: (Int) -> Void
    public let onRefresh: () -> Void
    public let onReloadForLayoutChange: (() -> Void)?
    public let onEditCredentials: (() -> Void)?
    public let onClose: () -> Void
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
    public let offlineStatus: ((VFSEntry) -> OfflineBadgeState?)?
    public let onToggleOfflineDownload: ((VFSEntry) -> Void)?
    public let entryProgress: ((VFSEntry) -> EpisodeProgressSnapshot?)?
    public let onRescanFolder: ((VFSEntry) -> Void)?
    public let onSelectCastMember: ((String) -> Void)?
    public let onRenameEntry: ((VFSEntry, String) async -> String?)?
    public let onDeleteEntry: ((VFSEntry) async -> String?)?

    @State private var selectedEntry: VFSEntry?
    @State private var selectedMergedVersions: [VFSEntry]?
    @State private var isAutoEnteredDetail: Bool = false
    @State private var renamingEntry: VFSEntry?
    @State private var renameDraft: String = ""
    @State private var deletingEntry: VFSEntry?
    @State private var fileActionError: String?
    @AppStorage("files.listMode") private var listMode = false
    @AppStorage("files.sort") private var fileSort = 0
    @AppStorage("files.unwatchedOnly") private var unwatchedOnly = false
    @AppStorage(MediaLanguage.metadata.key) private var metadataLanguage = "auto"
    @AppStorage(MediaLanguage.artwork.key) private var artworkLanguage = "auto"
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @Environment(\.scanningArtwork) private var scanningArtwork
    @Environment(\.directoryCacheVersion) private var directoryCacheVersion
    @State private var entryCardInfos: [String: FolderPosterCardInfo] = [:]
    @State private var editingMetadataEntry: VFSEntry?
    @State private var refreshToken = 0

    public init(
        source: NetworkMediaSourceConfig,
        breadcrumbs: [(title: String, path: String)],
        entries: [VFSEntry],
        isLoading: Bool,
        errorMessage: String?,
        onOpenDirectory: @escaping (VFSEntry) -> Void,
        onPlayEntry: @escaping (VFSEntry) -> Void,
        onPlayFromBeginning: ((VFSEntry) -> Void)? = nil,
        onNavigateUp: @escaping () -> Void,
        onSelectBreadcrumb: @escaping (Int) -> Void,
        onRefresh: @escaping () -> Void,
        onReloadForLayoutChange: (() -> Void)? = nil,
        onClose: @escaping () -> Void,
        onEditCredentials: (() -> Void)? = nil,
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
        onToggleFavorited: ((VFSEntry, Bool) -> Void)? = nil,
        offlineStatus: ((VFSEntry) -> OfflineBadgeState?)? = nil,
        onToggleOfflineDownload: ((VFSEntry) -> Void)? = nil,
        entryProgress: ((VFSEntry) -> EpisodeProgressSnapshot?)? = nil,
        onRescanFolder: ((VFSEntry) -> Void)? = nil,
        onSelectCastMember: ((String) -> Void)? = nil,
        onRenameEntry: ((VFSEntry, String) async -> String?)? = nil,
        onDeleteEntry: ((VFSEntry) async -> String?)? = nil
    ) {
        self.source = source
        self.breadcrumbs = breadcrumbs
        self.entries = entries
        self.isLoading = isLoading
        self.errorMessage = errorMessage
        self.onOpenDirectory = onOpenDirectory
        self.onPlayEntry = onPlayEntry
        self.onPlayFromBeginning = onPlayFromBeginning
        self.onNavigateUp = onNavigateUp
        self.onSelectBreadcrumb = onSelectBreadcrumb
        self.onRefresh = onRefresh
        self.onReloadForLayoutChange = onReloadForLayoutChange
        self.onClose = onClose
        self.onEditCredentials = onEditCredentials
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
        self.offlineStatus = offlineStatus
        self.onToggleOfflineDownload = onToggleOfflineDownload
        self.entryProgress = entryProgress
        self.onRescanFolder = onRescanFolder
        self.onSelectCastMember = onSelectCastMember
        self.onRenameEntry = onRenameEntry
        self.onDeleteEntry = onDeleteEntry
    }

    private func invalidateEntryCardCaches(for target: VFSEntry, relatedEntries: [VFSEntry] = []) {
        var keysToDrop = Set<String>([target.relativePath])
        let parentDir = (target.relativePath as NSString).deletingLastPathComponent
        if !parentDir.isEmpty && parentDir != "." && parentDir != "/" {
            keysToDrop.insert(parentDir)
        }
        for rel in relatedEntries { keysToDrop.insert(rel.relativePath) }
        if let merged = selectedMergedVersions {
            for m in merged { keysToDrop.insert(m.relativePath) }
        }
        for (k, info) in entryCardInfos {
            if info.resolvedVideo?.relativePath == target.relativePath {
                keysToDrop.insert(k)
            }
        }
        for key in keysToDrop {
            entryCardInfos.removeValue(forKey: key)
        }
        refreshToken &+= 1
    }

    @ViewBuilder private func metadataActions(_ entry: VFSEntry, relatedEntries: [VFSEntry] = [], resolvedVideo: VFSEntry? = nil) -> some View {
        let isCollection = entryCardInfos[entry.relativePath]?.isCollectionFolder == true
        let invalidateTargets = relatedEntries.isEmpty ? [entry] : relatedEntries
        if entry.isDirectory, let onRescanFolder {
            Button {
                onRescanFolder(entry)
            } label: {
                Label(uiText("扫描此文件夹", "Scan This Folder"), systemImage: "folder.badge.gearshape")
            }
        }
        let watchTarget = resolvedVideo ?? (entry.isPlayableVideo ? entry : nil)
        if let watchTarget, let onToggleWatched {
            let watched = isEntryWatched?(watchTarget) ?? false
            Button {
                onToggleWatched(watchTarget, !watched)
            } label: {
                Label(
                    watched ? uiText("标记为未看", "Mark as Unwatched") : uiText("标记为已看", "Mark as Watched"),
                    systemImage: watched ? "eye.slash" : "checkmark.circle"
                )
            }
        }
        if entry.isDirectory || entry.isPlayableVideo, onSearchMetadataCandidates != nil && onApplyMetadataCandidate != nil {
            Button {
                editingMetadataEntry = entry
            } label: {
                Label(uiText("修改元数据 / 重新匹配…"), systemImage: "magnifyingglass")
            }
        }
        if !isCollection, entry.isDirectory || entry.isPlayableVideo, let onInvalidateMetadata {
            Button {
                Task {
                    for target in invalidateTargets {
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
        if entry.isDirectory {
            let sourceKey = GalleryTitle.key(source)
            let pinned = HomeCustomizationStore.shared.isFolderPinned(sourceKey: sourceKey, relativePath: entry.relativePath)
            Button {
                if pinned {
                    HomeCustomizationStore.shared.unpinShortcut(id: "folder:\(sourceKey):\(entry.relativePath)")
                } else {
                    HomeCustomizationStore.shared.pinFolder(name: "\(source.name) · \(entry.name)", sourceKey: sourceKey, relativePath: entry.relativePath)
                }
            } label: {
                Label(
                    pinned ? uiText("从主屏幕取消固定", "Unpin from Home") : uiText("固定此目录到主屏幕", "Pin Folder to Home"),
                    systemImage: pinned ? "pin.slash" : "pin"
                )
            }
        }
        if (source.protocolKind == .smb || source.protocolKind == .webdav), onRenameEntry != nil {
            Button {
                renameDraft = entry.name
                renamingEntry = entry
            } label: {
                Label(uiText("重命名…", "Rename…"), systemImage: "pencil")
            }
        }
        if (source.protocolKind == .smb || source.protocolKind == .webdav), !entry.isDirectory, onDeleteEntry != nil {
            Button(role: .destructive) {
                deletingEntry = entry
            } label: {
                Label(uiText("删除远端文件…", "Delete Remote File…"), systemImage: "trash")
            }
        }
    }

    private func closeSelectedDetail() {
        let shouldPopDir = isAutoEnteredDetail
        if shouldPopDir && breadcrumbs.count > 1 {
            onNavigateUp()
        }
        selectedEntry = nil
        selectedMergedVersions = nil
        isAutoEnteredDetail = false
    }

    public var body: some View {
        DetailSlide(visible: selectedEntry != nil, onExit: closeSelectedDetail) {
            directoryListView
        } detail: {
            if let entry = selectedEntry {
                let merged = selectedMergedVersions
                let isMergedMovie = (merged?.count ?? 0) > 1
                VideoEntryDetailView(
                    entry: entry,
                    siblingEntries: isMergedMovie ? (merged ?? entries) : entries,
                    sourceLabel: source.name,
                    folderTitle: breadcrumbs.last?.title ?? source.name,
                    onBack: closeSelectedDetail,
                    onPlay: { chosen in
                        onPlayEntry(chosen)
                    },
                    onPlayFromBeginning: onPlayFromBeginning,
                    onLoadMetadata: onLoadEntryMetadata,
                    onLoadSiblingPoster: onLoadSiblingPoster,
                    onLoadEpisodeStill: onLoadEpisodeStill,
                    onSearchMetadataCandidates: onSearchMetadataCandidates,
                    onApplyMetadataCandidate: { candidate, target in
                        let updated = await onApplyMetadataCandidate?(candidate, target)
                        if updated != nil {
                            invalidateEntryCardCaches(for: target)
                        }
                        return updated
                    },
                    onInvalidateMetadata: onInvalidateMetadata.map { handler in
                        { target in
                            await handler(target)
                            invalidateEntryCardCaches(for: target)
                        }
                    },
                    entryProgress: entryProgress,
                    isEntryWatched: isEntryWatched,
                    onToggleWatched: onToggleWatched,
                    initialBookmarked: isEntryBookmarked?(entry) ?? false,
                    onToggleBookmarked: onToggleBookmarked.map { handler in { value in handler(entry, value) } },
                    initialFavorited: isEntryFavorited?(entry) ?? false,
                    onToggleFavorited: onToggleFavorited.map { handler in { value in handler(entry, value) } },
                    isEntryBookmarked: isEntryBookmarked,
                    onToggleEntryBookmarked: onToggleBookmarked,
                    isEntryFavorited: isEntryFavorited,
                    onToggleEntryFavorited: onToggleFavorited,
                    offlineStatus: offlineStatus,
                    onToggleOfflineDownload: onToggleOfflineDownload,
                    isSameTitleCollection: isMergedMovie,
                    forcedMediaType: isMergedMovie ? "movie" : nil,
                    onSelectCastMember: onSelectCastMember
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
                    if updated != nil {
                        invalidateEntryCardCaches(for: targetEntry)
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
        .onChange(of: [metadataLanguage, artworkLanguage]) { _, _ in
            entryCardInfos.removeAll()
            refreshToken &+= 1
        }
        .onChange(of: breadcrumbs.map(\.path)) { _, _ in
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
        .onChange(of: listMode) { _, _ in
            (onReloadForLayoutChange ?? onRefresh)()
        }
        .onAppear {
            autoEnterDetailIfSingleItemFolder(entries)
        }
        .alert(uiText("重命名远端文件", "Rename Remote File"), isPresented: Binding(
            get: { renamingEntry != nil },
            set: { if !$0 { renamingEntry = nil } }
        )) {
            TextField(uiText("新名称", "New Name"), text: $renameDraft)
            Button(uiText("取消", "Cancel"), role: .cancel) { renamingEntry = nil }
            Button(uiText("确定", "Rename")) {
                guard let target = renamingEntry, let handler = onRenameEntry else { return }
                let draft = renameDraft
                renamingEntry = nil
                Task {
                    if let err = await handler(target, draft) {
                        fileActionError = err
                    }
                }
            }
        } message: {
            Text(renamingEntry?.name ?? "")
        }
        .alert(uiText("确认删除远端文件？", "Delete Remote File?"), isPresented: Binding(
            get: { deletingEntry != nil },
            set: { if !$0 { deletingEntry = nil } }
        )) {
            Button(uiText("取消", "Cancel"), role: .cancel) { deletingEntry = nil }
            Button(uiText("删除", "Delete"), role: .destructive) {
                guard let target = deletingEntry, let handler = onDeleteEntry else { return }
                deletingEntry = nil
                Task {
                    if let err = await handler(target) {
                        fileActionError = err
                    }
                }
            }
        } message: {
            Text(uiText("将永久删除远端「\(deletingEntry?.name ?? "")」，此操作不可撤销。", "Permanently delete \"\(deletingEntry?.name ?? "")\" on server? This cannot be undone."))
        }
        .alert(uiText("远端操作失败", "Remote Action Failed"), isPresented: Binding(
            get: { fileActionError != nil },
            set: { if !$0 { fileActionError = nil } }
        )) {
            Button(uiText("好", "OK"), role: .cancel) { fileActionError = nil }
        } message: {
            Text(fileActionError ?? "")
        }
    }

    /// 若当前点进的子目录仅包含 1 部影片或一整季电视剧（无子目录），在海报网格模式下自动直接进入详情页；列表模式保留文件浏览。
    private func autoEnterDetailIfSingleItemFolder(_ list: [VFSEntry]) {
        guard !listMode, !isLoading, selectedEntry == nil, breadcrumbs.count > 1 else { return }
        if let primaryVideo = FolderPosterGridHelper.autoDetailPrimaryVideo(in: list) {
            isAutoEnteredDetail = true
            selectedEntry = primaryVideo
        }
    }

    @State private var positions = DirectoryPositions()
    private var viewportKey: DirectoryPositions.Key {
        .init(path: source.id + "\0" + (breadcrumbs.last?.path ?? ""), list: listMode)
    }

    private func openFolder(_ entry: VFSEntry) {
        positions.leave(viewportKey, item: entry.id, entries: listMode ? sortedListEntries : posterGridItems.map(\.primaryEntry))
        onOpenDirectory(entry)
    }

    private var displayEntries: [VFSEntry] {
        FileBrowserSorting.apply(
            entries: entries.filter { $0.isDirectory || $0.isPlayableVideo },
            sort: fileSort,
            unwatchedOnly: unwatchedOnly,
            isWatched: isEntryWatched,
            cardInfos: entryCardInfos
        )
    }

    private var sortedListEntries: [VFSEntry] {
        FileBrowserSorting.apply(
            entries: entries,
            sort: fileSort,
            unwatchedOnly: unwatchedOnly,
            isWatched: isEntryWatched,
            cardInfos: entryCardInfos
        )
    }

    private var posterGridItems: [FolderPosterGridItem] {
        FolderPosterGridHelper.groupedPosterGridItems(entries: displayEntries, cardInfos: entryCardInfos)
    }

    private var directoryListView: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let errorMessage {
                HStack(spacing: 10) {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                    Spacer()
                    if errorMessage.contains("401"), let onEditCredentials {
                        Button(uiText("修改凭据"), action: onEditCredentials).buttonStyle(.bordered).fixedSize()
                    } else {
                        Button(uiText("重试"), action: onRefresh).buttonStyle(.bordered)
                    }
                }
                .padding(12)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 20)
                .padding(.top, 12)
            }

            let activeEmpty = listMode ? sortedListEntries.isEmpty : displayEntries.isEmpty
            let filteredAllOut = activeEmpty && unwatchedOnly && (listMode ? !entries.isEmpty : entries.contains { $0.isDirectory || $0.isPlayableVideo })
            if isLoading && activeEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                    Text(uiText("正在连接并读取远端目录…"))
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.6))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredAllOut && errorMessage == nil {
                ContentUnavailableView {
                    Label(uiText("全部条目均已观看", "All Items Watched"), systemImage: "checkmark.circle")
                } description: {
                    Text(uiText("当前已开启「仅显示未观看」筛选。", "Unwatched Only filter is active."))
                } actions: {
                    Button(uiText("显示全部", "Show All")) {
                        unwatchedOnly = false
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else if activeEmpty && errorMessage == nil {
                ContentUnavailableView(
                    uiText("当前目录为空"),
                    systemImage: "folder",
                    description: Text(uiText("未发现子目录或可播放媒体条目。"))
                )
            } else if !listMode {
                let gridItems = posterGridItems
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
                            let resolvedVideo: VFSEntry? = item.mergedVideos.first
                                ?? (item.cardInfo?.isCollectionFolder == true ? nil : item.cardInfo?.resolvedVideo)
                                ?? (entry.isPlayableVideo ? entry : nil)
                            let progressSnap = resolvedVideo.flatMap { entryProgress?($0) }
                            let progressFrac: Double? = {
                                guard let s = progressSnap, s.duration > 0, !s.isCompleted(threshold: 0.90), s.seconds > 5 else { return nil }
                                return min(max(s.seconds / s.duration, 0), 1)
                            }()
                            FolderPosterCard(
                                entry: entry,
                                cardInfo: item.cardInfo,
                                versionCount: item.mergedVideos.count,
                                isWatched: resolvedVideo.map { isEntryWatched?($0) ?? false } ?? false,
                                progressFraction: progressFrac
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
                            .contextMenu { metadataActions(entry, relatedEntries: item.memberEntries, resolvedVideo: resolvedVideo) }
                            .task(id: "\(entry.relativePath)#\(scanningArtwork ? "scan" : "ready")#\(directoryCacheVersion)#\(refreshToken)#\(selectedEntry == nil ? "grid" : "detail")") {
                                guard selectedEntry == nil, entryCardInfos[entry.relativePath]?.posterData == nil else { return }
                                if let infoLoader = onLoadCardInfo {
                                    let previous = entryCardInfos[entry.relativePath]
                                    let info = await infoLoader(entry)
                                    guard !Task.isCancelled, selectedEntry == nil, entryCardInfos[entry.relativePath] == previous else { return }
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
                let listItems = sortedListEntries
                List(listItems) { entry in
                    let watched = entry.isPlayableVideo ? (isEntryWatched?(entry) ?? false) : false
                    let progressSnap = entry.isPlayableVideo ? entryProgress?(entry) : nil
                    let progressFrac: Double? = {
                        guard let s = progressSnap, s.duration > 0, !watched, s.seconds > 5 else { return nil }
                        return min(max(s.seconds / s.duration, 0), 1)
                    }()
                    HStack(spacing: 12) {
                        FileStyle.cover(entry.isDirectory ? "folder" : (entry.isPlayableVideo ? "film" : "doc"), compact: true)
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
                                    if let frac = progressFrac {
                                        Text("\(Int((frac * 100).rounded()))%")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(Color.orbirayAccent)
                                    }
                                }
                            }
                        }

                        Spacer()

                        if watched {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.callout)
                                .foregroundStyle(Color.orbirayAccent)
                        }

                        if entry.isDirectory || entry.isPlayableVideo {
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .contentShape(Rectangle())
                    .fileAction {
                        if entry.isDirectory {
                            openFolder(entry)
                        } else if entry.isPlayableVideo {
                            isAutoEnteredDetail = false
                            selectedEntry = entry
                        }
                    }
                    .contextMenu { metadataActions(entry) }
                    .listRowBackground(Color.black)
                }
                .listStyle(.plain)
                #if !os(tvOS)
                .scrollContentBackground(.hidden)
                #endif
                .modifier(DirectoryViewport(positions: positions, key: viewportKey, entries: listItems))
            }
        }
        .modifier(DirectoryStyle(title: breadcrumbs.last?.title ?? source.name,
                                 back: breadcrumbs.count > 1 ? onNavigateUp : onClose,
                                 root: breadcrumbs.count > 1 ? onClose : nil,
                                 refresh: {
                                     entryCardInfos.removeAll()
                                     refreshToken &+= 1
                                     onRefresh()
                                 },
                                 breadcrumbs: breadcrumbs,
                                 onSelectBreadcrumb: onSelectBreadcrumb))
    }
}

/// 「文件」海报网格展示项：当多个视频文件或单片目录刮削到同一部电影（相同 `mediaIdentity`）时，自动合并为 1 张海报并保留全部可选版本。
public struct FolderPosterGridItem: Identifiable, Sendable {
    public var id: String { primaryEntry.id }
    public let primaryEntry: VFSEntry
    public let mergedVideos: [VFSEntry]
    public let memberEntries: [VFSEntry]
    public let cardInfo: FolderPosterCardInfo?

    public var isMergedMultiVersion: Bool { mergedVideos.count > 1 }
}

/// 文件夹海报网格共用工具：识别单片/单季目录并渲染 Infuse 2:3 竖版海报卡片。
public enum FolderPosterGridHelper {
    /// 将文件海报网格中刮削为同一部电影（相同 `mediaIdentity`）的多个文件/单片目录合并为单张海报卡片，
    /// 默认保留画质/体积最高者为主版本，并在点击后将全部版本透传给详情页版本选择器。
    public static func groupedPosterGridItems(
        entries: [VFSEntry],
        cardInfos: [String: FolderPosterCardInfo]
    ) -> [FolderPosterGridItem] {
        struct MovieGroup {
            var members: [(entry: VFSEntry, video: VFSEntry, info: FolderPosterCardInfo)]
        }

        enum Slot {
            case single(VFSEntry)
            case movieGroup(String)
        }

        var slots: [Slot] = []
        slots.reserveCapacity(entries.count)
        var groupsByIdentity: [String: MovieGroup] = [:]

        for entry in entries {
            if let info = cardInfos[entry.relativePath],
               !info.isCollectionFolder,
               let identity = info.mediaIdentity,
               identity.hasPrefix("movie:") {
                let video: VFSEntry? = entry.isDirectory ? info.resolvedVideo : (entry.isPlayableVideo ? entry : nil)
                if let video {
                    if groupsByIdentity[identity] == nil {
                        slots.append(.movieGroup(identity))
                        groupsByIdentity[identity] = MovieGroup(members: [])
                    }
                    groupsByIdentity[identity]?.members.append((entry, video, info))
                    continue
                }
            }
            slots.append(.single(entry))
        }

        var result: [FolderPosterGridItem] = []
        result.reserveCapacity(slots.count)
        for slot in slots {
            switch slot {
            case .single(let entry):
                result.append(FolderPosterGridItem(
                    primaryEntry: entry,
                    mergedVideos: [],
                    memberEntries: [entry],
                    cardInfo: cardInfos[entry.relativePath]
                ))
            case .movieGroup(let identity):
                guard let group = groupsByIdentity[identity], !group.members.isEmpty else { continue }
                if group.members.count == 1 {
                    let only = group.members[0]
                    result.append(FolderPosterGridItem(
                        primaryEntry: only.entry,
                        mergedVideos: [],
                        memberEntries: [only.entry],
                        cardInfo: only.info
                    ))
                    continue
                }
                let sortedVideos = VideoFilenameMetadataParser.sortVersions(group.members.map(\.video))
                let primaryVideoPath = sortedVideos.first?.relativePath
                let primaryMember = group.members.first(where: { $0.video.relativePath == primaryVideoPath }) ?? group.members[0]
                let bestInfo = group.members.map(\.info).first(where: { $0.posterData != nil && !$0.needsReview })
                    ?? group.members.map(\.info).first(where: { $0.posterData != nil })
                    ?? primaryMember.info
                result.append(FolderPosterGridItem(
                    primaryEntry: primaryMember.entry,
                    mergedVideos: sortedVideos,
                    memberEntries: group.members.map(\.entry),
                    cardInfo: bestInfo
                ))
            }
        }
        return result
    }
    /// 常见附属字幕/花絮/系统隐藏目录，不影响单片或单季文件夹的判定。
    private static let ignorableAuxiliaryDirNames: Set<String> = [
        "subs", "subtitles", "subtitle", "sub", "extras", "extra",
        "featurettes", "sample", "samples", "behind the scenes",
        "deleted scenes", "trailers", "artwork", "extrafanart", "extrathumbs"
    ]

    /// 返回目录下有意义的子目录（排除隐藏目录、系统目录及字幕/花絮等辅助目录）。
    public static func meaningfulSubdirectories(in entries: [VFSEntry]) -> [VFSEntry] {
        entries.filter { entry in
            guard entry.isDirectory else { return false }
            let lower = entry.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.hasPrefix(".") || lower.hasPrefix("@") { return false }
            if ignorableAuxiliaryDirNames.contains(lower) { return false }
            return true
        }
    }

    /// 沿单子目录链向下递归查找唯一主视频（支持深层嵌套的电影/剧集目录，如 `剧名/修复版/001.mkv` 或 `A/B/movie.mkv`）。
    /// 当任一层出现多个有意义的子目录、或出现多部非剧集独立影片时返回 `nil`（保持合集/分类文件夹不被刮削）。
    public static func resolveDeepPrimaryVideo(
        in entries: [VFSEntry],
        maxDepth: Int = 6,
        listChildren: (String) async -> [VFSEntry]?
    ) async -> VFSEntry? {
        var currentEntries = entries
        var depth = 0
        while depth < maxDepth {
            guard !Task.isCancelled else { return nil }
            if let direct = autoDetailPrimaryVideo(in: currentEntries) {
                return direct
            }
            let videos = currentEntries.filter { !$0.isDirectory && $0.isPlayableVideo }
            guard videos.isEmpty else { return nil }
            let subdirs = meaningfulSubdirectories(in: currentEntries)
            guard subdirs.count == 1 else { return nil }
            guard let next = await listChildren(subdirs[0].relativePath), !Task.isCancelled else { return nil }
            currentEntries = next
            depth += 1
        }
        return autoDetailPrimaryVideo(in: currentEntries)
    }

    private static let categoryFolderNames: Set<String> = [
        "anime", "film", "films", "movie", "movies", "tv", "tv series", "tv shows",
        "series", "drama", "documentary", "documentaries", "video", "videos",
        "动漫", "动画", "番剧", "电影", "电视剧", "剧集", "纪录片", "综艺"
    ]

    /// 仅用于海报网格视图：将「多季电视剧文件夹」或「电影合集文件夹」（如 `MCU`、`Mission.Impossible`、`Breaking.Bad`）
    /// 递归平铺展开到外层网格，直到遇到「单一影片/一整季电视剧」叶子目录或直接视频文件为止。
    /// 顶级分类目录（如 `Anime`、`Film`、`TV series`）及列表/文件夹视图不受影响，始终保持原始目录层级。
    public static func flattenMultiSeasonFolders(
        in entries: [VFSEntry],
        maxDepth: Int = 3,
        listChildren: @escaping @Sendable (String) async -> [VFSEntry]?
    ) async -> [VFSEntry] {
        guard !entries.isEmpty else { return [] }
        guard maxDepth > 0 else { return entries }

        // 先按 6 并发批量读取本层需要检查的子目录，保序拼接结果，消除大目录进入时的串行 IO 等待。
        var candidateIndices: [Int] = []
        candidateIndices.reserveCapacity(entries.count)
        for (idx, entry) in entries.enumerated() {
            let lowerName = entry.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if entry.isDirectory && !categoryFolderNames.contains(lowerName) {
                candidateIndices.append(idx)
            }
        }
        var childrenByIndex: [Int: [VFSEntry]] = [:]
        if !candidateIndices.isEmpty {
            let maxConcurrency = min(6, candidateIndices.count)
            await withTaskGroup(of: (Int, [VFSEntry]?).self) { group in
                var cursor = 0
                func submitNext() {
                    guard cursor < candidateIndices.count else { return }
                    let idx = candidateIndices[cursor]
                    cursor += 1
                    let relPath = entries[idx].relativePath
                    group.addTask {
                        guard !Task.isCancelled else { return (idx, nil) }
                        return (idx, await listChildren(relPath))
                    }
                }
                for _ in 0..<maxConcurrency { submitNext() }
                for await (idx, loaded) in group {
                    if let loaded { childrenByIndex[idx] = loaded }
                    if !Task.isCancelled { submitNext() }
                }
            }
        }

        var result: [VFSEntry] = []
        result.reserveCapacity(entries.count)
        for (idx, entry) in entries.enumerated() {
            guard !Task.isCancelled else { break }
            guard let children = childrenByIndex[idx] else {
                result.append(entry)
                continue
            }
            // 本身已是「单一影片/一整季电视剧」叶子目录 -> 作为一张海报卡片保留
            if autoDetailPrimaryVideo(in: children) != nil {
                result.append(entry)
                continue
            }
            let videos = children.filter { !$0.isDirectory && $0.isPlayableVideo }
            let subdirs = meaningfulSubdirectories(in: children)
            guard !videos.isEmpty || !subdirs.isEmpty else {
                result.append(entry)
                continue
            }
            // 优先展开全季目录并按季号排序
            if videos.isEmpty && subdirs.count >= 2 && subdirs.allSatisfy({ TMDBMetadataCacheService.explicitSeason(in: $0.name) != nil }) {
                let sorted = subdirs.sorted {
                    let ls = TMDBMetadataCacheService.explicitSeason(in: $0.name) ?? Int.max
                    let rs = TMDBMetadataCacheService.explicitSeason(in: $1.name) ?? Int.max
                    if ls != rs { return ls < rs }
                    return $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
                result.append(contentsOf: sorted)
            } else {
                let expanded = await flattenMultiSeasonFolders(in: subdirs + videos, maxDepth: maxDepth - 1, listChildren: listChildren)
                result.append(contentsOf: expanded)
            }
        }
        return result
    }

    /// 判断目录是否为「仅含 1 部影片」或「仅含一整季电视剧」的叶子媒体目录；若是，返回应展示详情的主视频。
    /// 若目录下包含其他媒体子文件夹，或包含多部独立非剧集影片，则返回 `nil`（判定为普通分类/收纳文件夹，不参与刮削）。
    public static func autoDetailPrimaryVideo(in entries: [VFSEntry]) -> VFSEntry? {
        let meaningfulSubdirs = meaningfulSubdirectories(in: entries)
        guard meaningfulSubdirs.isEmpty else { return nil }

        let videos = entries.filter { !$0.isDirectory && $0.isPlayableVideo }
        guard !videos.isEmpty else { return nil }
        if videos.count == 1 {
            return videos[0]
        }
        // 多集目录：单趟 O(N) 解析季集号并找最小首集，避免 O(N log N) 正则排序拖慢长剧集文件夹进入。
        var episodeCount = 0
        var best: (entry: VFSEntry, se: (season: Int, episode: Int)?)?
        for video in videos {
            let se = VideoFilenameMetadataParser.extractSeasonEpisode(from: video)
            if se != nil { episodeCount += 1 }
            if let current = best {
                let isBetter: Bool = {
                    switch (se, current.se) {
                    case let (l?, r?):
                        if l.season != r.season { return l.season < r.season }
                        if l.episode != r.episode { return l.episode < r.episode }
                        return video.name.localizedStandardCompare(current.entry.name) == .orderedAscending
                    case (_?, nil):
                        return true
                    case (nil, _?):
                        return false
                    default:
                        return video.name.localizedStandardCompare(current.entry.name) == .orderedAscending
                    }
                }()
                if isBetter { best = (video, se) }
            } else {
                best = (video, se)
            }
        }
        if episodeCount * 2 >= videos.count {
            return best?.entry
        }
        // 若文件夹内多条视频均为同一部电影的不同版本（如 4K HDR + 1080p），视为单部电影叶子目录而非合集目录，保留同目录字幕与封面。
        if episodeCount == 0 && videos.count >= 2 {
            var commonKey: String?
            var allSameMovie = true
            for video in videos {
                let q = TMDBMetadataCacheService.extractSearchQuery(from: video.name)
                let normalized = q.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !normalized.isEmpty else {
                    allSameMovie = false
                    break
                }
                let k = "\(normalized)|\(q.year ?? "")"
                if let existing = commonKey {
                    if existing != k {
                        allSameMovie = false
                        break
                    }
                } else {
                    commonKey = k
                }
            }
            if allSameMovie {
                return VideoFilenameMetadataParser.sortVersions(videos).first
            }
        }
        // 多部独立电影放在同一文件夹 -> 视为合集文件夹，不对应单一影片
        return nil
    }

    public static func subtitleLabel(for entry: VFSEntry, scrapedYear: String? = nil) -> String? {
        let name = entry.name
        if !entry.isDirectory, let episode = VideoFilenameMetadataParser.extractSeasonEpisode(from: entry) {
            return uiText("第 \(episode.season) 季 · 第 \(episode.episode) 集", "Season \(episode.season) · Episode \(episode.episode)")
        }
        if let season = TMDBMetadataCacheService.explicitSeason(in: name) {
            return uiText("第 \(season) 季", "Season \(season)")
        }
        if let scrapedYear, !scrapedYear.isEmpty {
            return scrapedYear
        }
        if let year = VideoFilenameMetadataParser.parse(filename: name).year {
            return year
        }
        return entry.isDirectory ? uiText("文件夹") : VideoFilenameMetadataParser.parse(filename: name).resolution
    }
}

public struct FolderPosterCard: View {
    public let entry: VFSEntry
    public let cardInfo: FolderPosterCardInfo?
    public let versionCount: Int
    public let isWatched: Bool
    public let progressFraction: Double?

    public init(entry: VFSEntry, posterData: Data?) {
        self.entry = entry
        self.cardInfo = posterData.map { FolderPosterCardInfo(posterData: $0) }
        self.versionCount = 1
        self.isWatched = false
        self.progressFraction = nil
    }

    public init(
        entry: VFSEntry,
        cardInfo: FolderPosterCardInfo?,
        versionCount: Int = 1,
        isWatched: Bool = false,
        progressFraction: Double? = nil
    ) {
        self.entry = entry
        self.cardInfo = cardInfo
        self.versionCount = versionCount
        self.isWatched = isWatched
        self.progressFraction = progressFraction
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
            return uiText("文件夹")
        }
        return FolderPosterGridHelper.subtitleLabel(for: entry, scrapedYear: cardInfo?.year) ?? " "
    }

    public var body: some View {
        let posterBytes = isPlainCollectionFolder ? nil : cardInfo?.posterData
        let posterKey: String = {
            guard let posterBytes, !posterBytes.isEmpty else { return "" }
            return LocalPosterImageCache.dataCacheKey(prefix: entry.relativePath, data: posterBytes, maxPixelSize: 360)
        }()
        VStack(alignment: .leading, spacing: 6) {
            AsyncDataPosterImage(
                data: posterBytes,
                cacheKey: posterKey,
                maxPixelSize: 360,
                placeholderSymbol: entry.isDirectory ? "folder" : "film"
            )
            .overlay(alignment: .topTrailing) {
                if versionCount > 1 {
                    HStack(spacing: 3) {
                        Image(systemName: "square.stack.3d.up")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("\(versionCount)")
                            .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.72), in: Capsule())
                    .padding(6)
                }
            }
            .overlay(alignment: .topLeading) {
                if isWatched {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.orbirayAccent)
                        .padding(4)
                        .background(.black.opacity(0.68), in: Circle())
                        .padding(6)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let progressFraction, progressFraction > 0 {
                    GeometryReader { g in
                        Color.orbirayAccent.frame(width: g.size.width * min(progressFraction, 1))
                    }
                    .frame(height: 4)
                    .background(.black.opacity(0.55))
                    .clipShape(RoundedRectangle(cornerRadius: 2))
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
            }
            MediaTitleLabel(title: cleanTitle).foregroundStyle(.white)
                .frame(minHeight: 28, alignment: .top)
            Text(isPlainCollectionFolder ? " " : (cardInfo?.needsReview == true ? uiText("待确认") : subtitleText))
                .font(.caption)
                .foregroundStyle(cardInfo?.needsReview == true ? Color.orange : Color.secondary)
                .lineLimit(1)
                .opacity(isPlainCollectionFolder ? 0 : 1)
        }
    }
}
