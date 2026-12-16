import NetworkClient
import SwiftUI
import VFSKit

public struct MediaSourceRowViewModel: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let protocolName: String
    public let boundLocalPath: String?
    public let isBindingMissingOnDisk: Bool
    public let lastScanSummary: String?
    public let isScanning: Bool

    public init(
        id: String,
        name: String,
        protocolName: String,
        boundLocalPath: String? = nil,
        isBindingMissingOnDisk: Bool = false,
        lastScanSummary: String? = nil,
        isScanning: Bool = false
    ) {
        self.id = id
        self.name = name
        self.protocolName = protocolName
        self.boundLocalPath = boundLocalPath
        self.isBindingMissingOnDisk = isBindingMissingOnDisk
        self.lastScanSummary = lastScanSummary
        self.isScanning = isScanning
    }
}

public struct MediaSourcesView: View {
    public let isSignedIn: Bool
    public let sources: [MediaSourceRowViewModel]
    public let networkSources: [NetworkMediaSourceConfig]
    public let networkScanSummaries: [String: String]
    public let scanningNetworkSourceIDs: Set<String>
    public let isBusy: Bool
    public let statusMessage: String?
    public let errorMessage: String?
    public let activeNetworkSource: NetworkMediaSourceConfig?
    public let remoteBreadcrumbs: [(title: String, path: String)]
    public let remoteEntries: [VFSEntry]
    public let isRemoteLoading: Bool
    public let remoteErrorMessage: String?
    public let hasSavedSecret: (String) -> Bool
    public let onAddLocalFolder: () -> Void
    public let onScanSource: (String) -> Void
    public let onRebindSource: (String) -> Void
    public let onDeleteSource: (String) -> Void
    public let onRefreshSources: () -> Void
    public let onGoToSettings: () -> Void
    public let onSaveNetworkSource: (NetworkMediaSourceConfig, NetworkSourceSecret?, Bool) -> Void
    public let onDeleteNetworkSource: (String) -> Void
    public let onConnectNetworkSource: (NetworkMediaSourceConfig) -> Void
    public let onScanNetworkSource: (String) -> Void
    public let onOpenRemoteDirectory: (VFSEntry) -> Void
    public let onPlayRemoteEntry: (VFSEntry) -> Void
    public let onNavigateRemoteUp: () -> Void
    public let onSelectRemoteBreadcrumb: (Int) -> Void
    public let onRefreshRemoteDirectory: () -> Void
    public let onCloseRemoteBrowser: () -> Void
    public let onLoadRemoteEntryMetadata: ((VFSEntry, [VFSEntry]) async -> VideoEntryDetailMetadata?)?
    public let onLoadSiblingPoster: ((VFSEntry) async -> Data?)?
    public let onLoadCardInfo: ((VFSEntry) async -> FolderPosterCardInfo)?
    public let onLoadEpisodeStill: ((VFSEntry, Int, Int, String?) async -> Data?)?
    public let onSearchMetadataCandidates: ((String, String) async -> [MetadataSearchCandidate])?
    public let onApplyMetadataCandidate: ((MetadataSearchCandidate, VFSEntry) async -> VideoEntryDetailMetadata?)?
    public let onInvalidateMetadata: ((VFSEntry) async -> Void)?

    @State private var isPresentingEditor = false
    @State private var editingNetworkSource: NetworkMediaSourceConfig?

    public init(
        isSignedIn: Bool,
        sources: [MediaSourceRowViewModel],
        networkSources: [NetworkMediaSourceConfig] = [],
        networkScanSummaries: [String: String] = [:],
        scanningNetworkSourceIDs: Set<String> = [],
        isBusy: Bool = false,
        statusMessage: String? = nil,
        errorMessage: String? = nil,
        activeNetworkSource: NetworkMediaSourceConfig? = nil,
        remoteBreadcrumbs: [(title: String, path: String)] = [],
        remoteEntries: [VFSEntry] = [],
        isRemoteLoading: Bool = false,
        remoteErrorMessage: String? = nil,
        hasSavedSecret: @escaping (String) -> Bool = { _ in false },
        onAddLocalFolder: @escaping () -> Void,
        onScanSource: @escaping (String) -> Void,
        onRebindSource: @escaping (String) -> Void,
        onDeleteSource: @escaping (String) -> Void,
        onRefreshSources: @escaping () -> Void,
        onGoToSettings: @escaping () -> Void,
        onSaveNetworkSource: @escaping (NetworkMediaSourceConfig, NetworkSourceSecret?, Bool) -> Void = { _, _, _ in },
        onDeleteNetworkSource: @escaping (String) -> Void = { _ in },
        onConnectNetworkSource: @escaping (NetworkMediaSourceConfig) -> Void = { _ in },
        onScanNetworkSource: @escaping (String) -> Void = { _ in },
        onOpenRemoteDirectory: @escaping (VFSEntry) -> Void = { _ in },
        onPlayRemoteEntry: @escaping (VFSEntry) -> Void = { _ in },
        onNavigateRemoteUp: @escaping () -> Void = {},
        onSelectRemoteBreadcrumb: @escaping (Int) -> Void = { _ in },
        onRefreshRemoteDirectory: @escaping () -> Void = {},
        onCloseRemoteBrowser: @escaping () -> Void = {},
        onLoadRemoteEntryMetadata: ((VFSEntry, [VFSEntry]) async -> VideoEntryDetailMetadata?)? = nil,
        onLoadSiblingPoster: ((VFSEntry) async -> Data?)? = nil,
        onLoadCardInfo: ((VFSEntry) async -> FolderPosterCardInfo)? = nil,
        onLoadEpisodeStill: ((VFSEntry, Int, Int, String?) async -> Data?)? = nil,
        onSearchMetadataCandidates: ((String, String) async -> [MetadataSearchCandidate])? = nil,
        onApplyMetadataCandidate: ((MetadataSearchCandidate, VFSEntry) async -> VideoEntryDetailMetadata?)? = nil,
        onInvalidateMetadata: ((VFSEntry) async -> Void)? = nil
    ) {
        self.isSignedIn = isSignedIn
        self.sources = sources
        self.networkSources = networkSources
        self.networkScanSummaries = networkScanSummaries
        self.scanningNetworkSourceIDs = scanningNetworkSourceIDs
        self.isBusy = isBusy
        self.statusMessage = statusMessage
        self.errorMessage = errorMessage
        self.activeNetworkSource = activeNetworkSource
        self.remoteBreadcrumbs = remoteBreadcrumbs
        self.remoteEntries = remoteEntries
        self.isRemoteLoading = isRemoteLoading
        self.remoteErrorMessage = remoteErrorMessage
        self.hasSavedSecret = hasSavedSecret
        self.onAddLocalFolder = onAddLocalFolder
        self.onScanSource = onScanSource
        self.onRebindSource = onRebindSource
        self.onDeleteSource = onDeleteSource
        self.onRefreshSources = onRefreshSources
        self.onGoToSettings = onGoToSettings
        self.onSaveNetworkSource = onSaveNetworkSource
        self.onDeleteNetworkSource = onDeleteNetworkSource
        self.onConnectNetworkSource = onConnectNetworkSource
        self.onScanNetworkSource = onScanNetworkSource
        self.onOpenRemoteDirectory = onOpenRemoteDirectory
        self.onPlayRemoteEntry = onPlayRemoteEntry
        self.onNavigateRemoteUp = onNavigateRemoteUp
        self.onSelectRemoteBreadcrumb = onSelectRemoteBreadcrumb
        self.onRefreshRemoteDirectory = onRefreshRemoteDirectory
        self.onCloseRemoteBrowser = onCloseRemoteBrowser
        self.onLoadRemoteEntryMetadata = onLoadRemoteEntryMetadata
        self.onLoadSiblingPoster = onLoadSiblingPoster
        self.onLoadCardInfo = onLoadCardInfo
        self.onLoadEpisodeStill = onLoadEpisodeStill
        self.onSearchMetadataCandidates = onSearchMetadataCandidates
        self.onApplyMetadataCandidate = onApplyMetadataCandidate
        self.onInvalidateMetadata = onInvalidateMetadata
    }

    public var body: some View {
        Group {
            if let activeNetworkSource {
                RemoteSourceBrowserView(
                    source: activeNetworkSource,
                    breadcrumbs: remoteBreadcrumbs,
                    entries: remoteEntries,
                    isLoading: isRemoteLoading,
                    errorMessage: remoteErrorMessage,
                    onOpenDirectory: onOpenRemoteDirectory,
                    onPlayEntry: onPlayRemoteEntry,
                    onNavigateUp: onNavigateRemoteUp,
                    onSelectBreadcrumb: onSelectRemoteBreadcrumb,
                    onRefresh: onRefreshRemoteDirectory,
                    onClose: onCloseRemoteBrowser,
                    onLoadEntryMetadata: onLoadRemoteEntryMetadata,
                    onLoadSiblingPoster: onLoadSiblingPoster,
                    onLoadCardInfo: onLoadCardInfo,
                    onLoadEpisodeStill: onLoadEpisodeStill,
                    onSearchMetadataCandidates: onSearchMetadataCandidates,
                    onApplyMetadataCandidate: onApplyMetadataCandidate,
                    onInvalidateMetadata: onInvalidateMetadata
                )
            } else {
                sourceManagementList
            }
        }
        .sheet(isPresented: $isPresentingEditor) {
            NetworkSourceEditorSheet(
                editingSource: editingNetworkSource,
                hasExistingSecret: editingNetworkSource.map { hasSavedSecret($0.id) } ?? false,
                onSave: { config, secret, keepExisting in
                    onSaveNetworkSource(config, secret, keepExisting)
                    isPresentingEditor = false
                    editingNetworkSource = nil
                },
                onCancel: {
                    isPresentingEditor = false
                    editingNetworkSource = nil
                }
            )
        }
    }

    private var sourceManagementList: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("媒体源")
                    .font(.largeTitle.weight(.bold))
                if isBusy {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button {
                    editingNetworkSource = nil
                    isPresentingEditor = true
                } label: {
                    Label("添加网络源…", systemImage: "network.badge.shield.half.filled")
                }
                .buttonStyle(.borderedProminent)

                if isSignedIn {
                    Button(action: onRefreshSources) {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                    Button(action: onAddLocalFolder) {
                        Label("添加本地文件夹…", systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if let statusMessage {
                Label(statusMessage, systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            List {
                Section("网络媒体源（SMB / WebDAV / HTTP·HLS / Emby / Jellyfin / Plex）") {
                    if networkSources.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("尚未配置网络媒体源")
                                .font(.headline)
                            Text("支持 SMB2/3、WebDAV、HTTP/HLS、Emby、Jellyfin 与 Plex，密码与 Token 仅存于本机 Keychain，未登录也可直接连接浏览与点播。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button {
                                editingNetworkSource = nil
                                isPresentingEditor = true
                            } label: {
                                Label("立即添加网络源…", systemImage: "plus.circle.fill")
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.vertical, 6)
                    } else {
                        ForEach(networkSources) { src in
                            VStack(alignment: .leading, spacing: 8) {
                                Button {
                                    onConnectNetworkSource(src)
                                } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        HStack {
                                            Image(systemName: Self.iconName(for: src.protocolKind))
                                                .foregroundStyle(.blue)
                                            Text(src.name)
                                                .font(.headline)
                                            Text(src.protocolKind.rawValue.uppercased())
                                                .font(.caption2.monospaced().weight(.semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(.regularMaterial, in: Capsule())
                                            if hasSavedSecret(src.id) {
                                                Label("Keychain", systemImage: "key.fill")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                            if scanningNetworkSourceIDs.contains(src.id) {
                                                ProgressView().controlSize(.small)
                                            }
                                        }

                                        Text(src.displayAddress)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)

                                        if let summary = networkScanSummaries[src.id] {
                                            Text(summary)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("打开媒体源 " + src.name)

                                HStack(spacing: 10) {
                                    Button {
                                        onConnectNetworkSource(src)
                                    } label: {
                                        Label("连接浏览", systemImage: "arrow.right.circle.fill")
                                    }
                                    .buttonStyle(.borderedProminent)

                                    if isSignedIn {
                                        Button {
                                            onScanNetworkSource(src.id)
                                        } label: {
                                            Label(networkScanSummaries[src.id] == nil ? "扫描入库" : "再次扫描", systemImage: "magnifyingglass")
                                        }
                                        .buttonStyle(.bordered)
                                        .disabled(scanningNetworkSourceIDs.contains(src.id))
                                    }

                                    Button {
                                        editingNetworkSource = src
                                        isPresentingEditor = true
                                    } label: {
                                        Label("编辑", systemImage: "pencil")
                                    }
                                    .buttonStyle(.bordered)

                                    Spacer()

                                    Button(role: .destructive) {
                                        onDeleteNetworkSource(src.id)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                            .padding(.vertical, 6)
                        }
                    }
                }

                Section("本地媒体库目录（按账号同步）") {
                    if !isSignedIn {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("登录后可同步本地海报墙媒体源")
                                .font(.headline)
                            Text("本机目录绑定仅存于当前设备。未登录时仍可直接管理上方网络媒体源，或在「文件直连」/ ⌘O 播放本地视频。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("前往登录 / 注册", action: onGoToSettings)
                                .buttonStyle(.bordered)
                        }
                        .padding(.vertical, 6)
                    } else if sources.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("尚未添加本地文件夹媒体源")
                                .font(.headline)
                            Text("选择一个本地影片文件夹登记为媒体源，Orbiray 会离线提取文件名、本地 .nfo 与海报并生成海报墙。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("添加本地文件夹…", action: onAddLocalFolder)
                                .buttonStyle(.bordered)
                        }
                        .padding(.vertical, 6)
                    } else {
                        ForEach(sources) { source in
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Image(systemName: source.protocolName == "local" ? "folder.fill" : "externaldrive.connected.to.line.below")
                                        .foregroundStyle(.blue)
                                    Text(source.name)
                                        .font(.headline)
                                    Text(source.protocolName.uppercased())
                                        .font(.caption2.monospaced().weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.regularMaterial, in: Capsule())
                                    Spacer()
                                    if source.isScanning {
                                        ProgressView().controlSize(.small)
                                    }
                                }

                                if let path = source.boundLocalPath, !source.isBindingMissingOnDisk {
                                    Label("本机目录：\(path)", systemImage: "checkmark.seal")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                } else if let path = source.boundLocalPath, source.isBindingMissingOnDisk {
                                    Label("本机目录已失效（\(path)），请重新映射", systemImage: "exclamationmark.triangle")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                } else {
                                    Label("此媒体源尚未在当前设备绑定本地目录", systemImage: "folder.badge.questionmark")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }

                                if let summary = source.lastScanSummary {
                                    Text(summary)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                HStack(spacing: 10) {
                                    Button {
                                        onScanSource(source.id)
                                    } label: {
                                        Label(source.lastScanSummary == nil ? "扫描" : "再次扫描", systemImage: "magnifyingglass")
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(source.boundLocalPath == nil || source.isBindingMissingOnDisk || source.isScanning)

                                    Button {
                                        onRebindSource(source.id)
                                    } label: {
                                        Label("重新映射目录…", systemImage: "folder.badge.gearshape")
                                    }
                                    .buttonStyle(.bordered)

                                    Spacer()

                                    Button(role: .destructive) {
                                        onDeleteSource(source.id)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                            .padding(.vertical, 6)
                        }
                    }
                }
            }
        }
        .padding(24)
    }

    private static func iconName(for kind: VFSProtocolKind) -> String {
        switch kind {
        case .smb: return "externaldrive.connected.to.line.below.fill"
        case .webdav: return "cloud.fill"
        case .http: return "globe"
        case .emby, .jellyfin: return "play.tv.fill"
        case .plex: return "film.stack.fill"
        case .local: return "folder.fill"
        }
    }
}
